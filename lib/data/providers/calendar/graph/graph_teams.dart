part of 'graph_provider.dart';

bool _needsTeams(CalendarEvent event) =>
    event.conference?.type == ConferenceType.teams &&
    !event.conference!.isReady;

/// Never infer success from a pasted link, the location or isOnlineMeeting
/// alone. The calendar service must supply an actual Teams join URL.
String? _teamsLink(Map<String, dynamic> data) {
  if (data['isOnlineMeeting'] == false) return null;
  final provider = data['onlineMeetingProvider'];
  if (provider != null && provider != 'teamsForBusiness') return null;
  final meeting = data['onlineMeeting'];
  if (meeting is! Map || meeting['joinUrl'] is! String) return null;
  return confirmedJoinUrl(ConferenceType.teams, meeting['joinUrl']);
}

extension _GraphTeams on GraphProvider {
  String _eventPath(String id) =>
      '${GraphProvider._base}/me/events/${Uri.encodeComponent(id)}';

  Future<Map<String, dynamic>> _readTeams(String id) async {
    final result = await _dio.get(
      _eventPath(id),
      queryParameters: {
        r'$select':
            'id,isOnlineMeeting,onlineMeetingProvider,onlineMeeting,attendees,isCancelled,isOrganizer',
      },
      options: await _opts(),
    );
    final data = result.data as Map<String, dynamic>;
    if (data['id'] != id ||
        data['isCancelled'] == true ||
        data['isOrganizer'] == false) {
      throw StateError('Teams: событие недоступно для изменения организатором');
    }
    return data;
  }

  /// A create may return a calendar appointment but silently ignore Teams.
  /// Read it back, enable Teams on that exact appointment if necessary, and
  /// re-read after the PATCH. Never create a second appointment to recover.
  Future<Map<String, dynamic>> _confirmedTeams(
    String id, {
    String? etag,
  }) async {
    var data = await _readTeams(id);
    if (_teamsLink(data) == null && data['isOnlineMeeting'] != true) {
      await _dio.patch(
        _eventPath(id),
        data: {
          'isOnlineMeeting': true,
          'onlineMeetingProvider': 'teamsForBusiness',
        },
        options: await _opts(
          contentType: Headers.jsonContentType,
          etag: etag ?? data['@odata.etag'] as String?,
        ),
      );
      data = await _readTeams(id);
    }
    if (data['isOnlineMeeting'] != true || _teamsLink(data) == null) {
      await Future<void>.delayed(const Duration(milliseconds: 600));
      data = await _readTeams(id);
    }
    if (data['isOnlineMeeting'] != true || _teamsLink(data) == null) {
      throw StateError(
        'Teams: Microsoft 365 не подтвердил ссылку на звонок. '
        'Приглашения не отправлены.',
      );
    }
    return data;
  }

  // A PATCH can succeed as a calendar change while dropping the meeting.
  // Verify the final state before acknowledging the outbox operation.
  Future<Map<String, dynamic>> _afterPatch(
    String id,
    Map<String, dynamic> response,
    List? guests,
  ) async {
    bool complete(Map<String, dynamic> data) =>
        data['id'] == id &&
        data['isOnlineMeeting'] == true &&
        _teamsLink(data) != null &&
        (guests == null ||
            (data['attendees'] is List &&
                _sameGuests(data['attendees'], guests)));
    if (complete(response)) return response;
    final actual = await _readTeams(id);
    if (!complete(actual)) {
      throw StateError(
        'Teams: Microsoft 365 не подтвердил звонок и участников',
      );
    }
    return actual;
  }

  Future<Map<String, dynamic>> _readExternal(
    String id,
    ProvisionedConference room,
  ) async {
    final options = await _opts();
    options.headers!['Prefer'] = 'outlook.body-content-type="text"';
    final response = await _dio.get(
      _eventPath(id),
      queryParameters: {
        r'$select': 'id,body,attendees,isCancelled,isOrganizer',
      },
      options: options,
    );
    final data = response.data as Map<String, dynamic>;
    if (data['id'] != id ||
        data['isCancelled'] == true ||
        data['isOrganizer'] == false) {
      throw StateError('Outlook: событие недоступно');
    }
    room.verifyBody(data['body']?['content']);
    return data;
  }

  Future<CalendarEvent> _createWithConference(
    Account acc,
    Calendar cal,
    CalendarEvent event,
    Future<void> Function(CalendarEvent draft)? onDraft,
  ) async {
    final payload = _toGraph(event);
    final room = event.conference;
    final guests = payload.remove('attendees') as List;
    // The local UUID doubles as a stable Graph request ID if a POST response
    // is lost before we can checkpoint the real event identity.
    var id = event.source.providerEventId;
    var draft = event;
    if (id == null || id.isEmpty || event.id != '${acc.id}:$id') {
      if (event.id.isEmpty) throw StateError('Teams: нет локального ID');
      payload['transactionId'] = event.id;
      if (room is! ProvisionedConference) {
        if (event.description?.isNotEmpty == true) {
          payload['body'] = {
            'contentType': 'text',
            'content': event.description,
          };
        } else {
          payload.remove('body');
        }
      }
      if (event.location?.isNotEmpty != true) payload.remove('location');
      final result = await _dio.post(
        '${GraphProvider._base}/me/calendars/${_calId(cal)}/events',
        data: payload,
        options: await _opts(contentType: Headers.jsonContentType),
      );
      final raw = result.data as Map<String, dynamic>;
      id = raw['id'] as String?;
      if (id == null || id.isEmpty) throw StateError('Teams: нет ID события');
      draft = event
          .withLocalId('${acc.id}:$id')
          .copyWith(
            source: event.source.copyWith(
              providerEventId: id,
              etag: raw['@odata.etag'] as String?,
            ),
          );
      await onDraft?.call(draft);
    }
    final checked = room is ProvisionedConference
        ? await _readExternal(id, room)
        : await _confirmedTeams(id);
    final existing = checked['attendees'] as List?;
    if (existing == null) {
      throw StateError('Teams: не получен список участников');
    }
    final etag = checked['@odata.etag'] as String?;
    if (existing.isEmpty && guests.isNotEmpty) {
      final result = await _dio.patch(
        _eventPath(id),
        data: {'attendees': guests},
        options: await _opts(contentType: Headers.jsonContentType, etag: etag),
      );
      if (room is ProvisionedConference) {
        final actual = await _readExternal(id, room);
        if (actual['attendees'] is! List ||
            !_sameGuests(actual['attendees'], guests)) {
          throw StateError('Outlook: состав участников не подтверждён');
        }
        return draft.copyWith(
          source: draft.source.copyWith(etag: actual['@odata.etag']),
        );
      }
      final finalState = await _afterPatch(id, result.data, guests);
      return _withLink(draft, finalState, finalState['@odata.etag'] as String?);
    } else if (!_sameGuests(existing, guests)) {
      throw StateError('Teams: состав участников изменён в Outlook');
    }
    if (room is ProvisionedConference) {
      return draft.copyWith(source: draft.source.copyWith(etag: etag));
    }
    return _withLink(draft, checked, etag);
  }

  Future<CalendarEvent> _updateWithTeams(
    CalendarEvent event,
    String id,
    Map<String, dynamic> payload,
    String? etag, {
    bool series = false,
  }) async {
    final checked = await _confirmedTeams(id, etag: etag);
    payload.remove('isOnlineMeeting');
    payload.remove('onlineMeetingProvider');
    payload.remove('body');
    if (event.location?.isNotEmpty != true) payload.remove('location');
    if (payload['attendees'] != null &&
        checked['attendees'] is List &&
        _sameGuests(checked['attendees'], payload['attendees'])) {
      payload.remove('attendees');
    }
    final result = await _dio.patch(
      _eventPath(id),
      data: payload,
      options: await _opts(
        contentType: Headers.jsonContentType,
        etag: checked['@odata.etag'] as String? ?? etag,
      ),
    );
    final finalState = await _afterPatch(id, result.data, payload['attendees']);
    return _withLink(
      event,
      finalState,
      series ? null : finalState['@odata.etag'] as String?,
    );
  }

  CalendarEvent _withLink(
    CalendarEvent event,
    Map<String, dynamic> checked,
    String? etag,
  ) => event.copyWith(
    conference: Conference(
      type: ConferenceType.teams,
      joinUrl: _teamsLink(checked)!,
      accountId: account.id,
    ),
    source: event.source.copyWith(etag: etag),
  );

  bool _sameGuests(List actual, List wanted) {
    Set<String> emails(List list) => {
      for (final guest in list)
        (guest['emailAddress']['address'] as String).trim().toLowerCase(),
    };
    final a = emails(actual);
    final b = emails(wanted);
    return a.length == b.length && a.containsAll(b);
  }
}
