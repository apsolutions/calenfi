part of 'google_provider.dart';

bool _needsConfirmation(CalendarEvent e) =>
    e.conference is ProvisionedConference ||
    (e.conference?.type == ConferenceType.meet && !e.conference!.isReady);

String? _meetLink(Map<String, dynamic> data) {
  final conference = data['conferenceData'];
  final status = conference?['createRequest']?['status']?['statusCode'];
  final solution = conference?['conferenceSolution']?['key']?['type'];
  if ((status != null && status != 'success') ||
      (solution != null && solution != 'hangoutsMeet')) {
    return null;
  }
  final hangout = confirmedJoinUrl(ConferenceType.meet, data['hangoutLink']);
  if (hangout != null) return hangout;
  for (final entry in conference?['entryPoints'] as List? ?? const []) {
    if (entry['entryPointType'] == 'video') {
      final url = confirmedJoinUrl(ConferenceType.meet, entry['uri']);
      if (url != null) return url;
    }
  }
  return null;
}

extension _MeetWrites on GoogleProvider {
  Future<Map<String, dynamic>> _read(String path, String id) async {
    final raw =
        (await _dio.get(path, options: await _opts())).data
            as Map<String, dynamic>;
    if (raw['id'] != id ||
        raw['status'] == 'cancelled' ||
        raw['attendeesOmitted'] == true) {
      throw StateError('Google: событие или список участников недоступны');
    }
    return raw;
  }

  Future<Map<String, dynamic>> _confirmed(
    String path,
    String id,
    Conference room, {
    Map<String, dynamic>? initial,
  }) async {
    var data = initial ?? await _read(path, id);
    if (room is ProvisionedConference) {
      room.verifyBody(data['description']);
      return data;
    }
    for (var step = 0; step < 3; step++) {
      if (_meetLink(data) != null) return data;
      if (data['conferenceData']?['createRequest']?['status']?['statusCode'] ==
              'failure' ||
          step == 2) {
        break;
      }
      await Future<void>.delayed(Duration(milliseconds: 400 * (step + 1)));
      data = await _read(path, id);
    }
    throw StateError('Google Meet: Google не подтвердил ссылку на встречу');
  }

  bool _sameGuests(Map data, CalendarEvent event) {
    final actual = {
      for (final a in (data['attendees'] as List? ?? const []))
        if (a['organizer'] != true) (a['email'] as String).trim().toLowerCase(),
    };
    final expected = {
      for (final a in event.attendees)
        if (!a.isOrganizer) a.email.trim().toLowerCase(),
    };
    return actual.length == expected.length && actual.containsAll(expected);
  }

  CalendarEvent _result(
    CalendarEvent e,
    Map<String, dynamic> data, {
    bool series = false,
  }) {
    return e.copyWith(
      conference: e.conference is ProvisionedConference
          ? e.conference
          : Conference(
              type: ConferenceType.meet,
              joinUrl: _meetLink(data)!,
              accountId: account.id,
            ),
      source: series ? e.source : e.source.copyWith(etag: data['etag']),
    );
  }

  Future<CalendarEvent> _createConference(
    Account acc,
    Calendar cal,
    CalendarEvent e,
    DraftCallback? onDraft,
  ) async {
    final base =
        '${GoogleProvider._base}/calendars/${Uri.encodeComponent(_calId(cal))}/events';
    final external = e.conference is ProvisionedConference;
    final remote = e.source.providerEventId;
    final resumed = remote != null && e.id == '${acc.id}:$remote';
    // Google accepts hexadecimal event IDs. A lost POST response must not
    // cause a second appointment or an invitation to somebody else's event.
    if (e.id.isEmpty) throw StateError('Google: нет локального ID');
    final id = resumed ? remote : sha256.convert(utf8.encode(e.id)).toString();
    final path = '$base/$id';
    final payload = _toGoogle(e, withMeet: !external);
    final guests = (payload.remove('attendees') as List);
    var draft = e;
    if (!resumed) {
      payload['id'] = id;
      payload['extendedProperties'] = {
        'private': {'calenfiDraft': e.id},
      };
      Map<String, dynamic> created;
      try {
        created = (await _dio.post(
          base,
          data: payload,
          queryParameters: {if (!external) 'conferenceDataVersion': '1'},
          options: await _opts(contentType: Headers.jsonContentType),
        )).data;
      } on DioException catch (error) {
        if (error.response?.statusCode != 409) rethrow;
        created = await _read(path, id);
        if (created['extendedProperties']?['private']?['calenfiDraft'] != e.id) {
          rethrow;
        }
      }
      if (created['id'] != id) throw StateError('Google: другой ID события');
      draft = e
          .withLocalId('${acc.id}:$id')
          .copyWith(
            source: e.source.copyWith(
              providerEventId: id,
              etag: created['etag'],
            ),
          );
      await onDraft?.call(draft);
    }
    var data = await _confirmed(path, id, e.conference!);
    if (!_sameGuests(data, e)) {
      if ((data['attendees'] as List? ?? const []).any(
        (a) => a['organizer'] != true,
      )) {
        throw StateError('Google: состав участников изменён в календаре');
      }
      await _dio.patch(
        path,
        data: {'attendees': guests},
        queryParameters: {'sendUpdates': 'all', 'conferenceDataVersion': '1'},
        options: await _opts(
          contentType: Headers.jsonContentType,
          etag: data['etag'],
        ),
      );
      data = await _confirmed(path, id, e.conference!);
      if (!_sameGuests(data, e)) {
        throw StateError('Google: состав участников не подтверждён');
      }
    }
    return _result(draft, data);
  }

  Future<CalendarEvent> _updateConference(
    CalendarEvent e,
    String calId,
    String id,
    Map<String, dynamic> payload,
    String? etag, {
    bool series = false,
  }) async {
    final path = '${GoogleProvider._base}/calendars/$calId/events/$id';
    final room = e.conference!;
    if (room is! ProvisionedConference) {
      var prior = await _read(path, id);
      final status =
          prior['conferenceData']?['createRequest']?['status']?['statusCode'];
      if (_meetLink(prior) == null && status != 'pending') {
        await _dio.patch(
          path,
          data: {
            'conferenceData': {
              'createRequest': {
                'requestId': const Uuid().v4(),
                'conferenceSolutionKey': {'type': 'hangoutsMeet'},
              },
            },
          },
          queryParameters: {'conferenceDataVersion': '1'},
          options: await _opts(
            contentType: Headers.jsonContentType,
            etag: etag ?? prior['etag'],
          ),
        );
        prior = await _read(path, id);
      }
      final confirmed = await _confirmed(path, id, room, initial: prior);
      etag = confirmed['etag'] ?? etag;
      if (_sameGuests(confirmed, e)) payload.remove('attendees');
    }
    await _dio.patch(
      path,
      data: payload,
      queryParameters: {
        'conferenceDataVersion': '1',
        if (payload.containsKey('attendees')) 'sendUpdates': 'all',
      },
      options: await _opts(contentType: Headers.jsonContentType, etag: etag),
    );
    final data = await _confirmed(path, id, room);
    if (payload.containsKey('attendees') && !_sameGuests(data, e)) {
      throw StateError('Google: состав участников не подтверждён');
    }
    return _result(e, data, series: series);
  }
}
