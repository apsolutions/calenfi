import 'dart:convert';
import 'dart:typed_data';

import 'package:calenfi/data/local/db/database.dart' show AppDatabase;
import 'package:calenfi/data/providers/calendar/graph/graph_provider.dart';
import 'package:calenfi/data/providers/calendar/graph/graph_token.dart';
import 'package:calenfi/data/providers/calendar/provider_registry.dart';
import 'package:calenfi/data/repositories/account_repository.dart';
import 'package:calenfi/data/repositories/event_repository.dart';
import 'package:calenfi/data/secure/credential_source.dart';
import 'package:calenfi/domain/models/account.dart';
import 'package:calenfi/domain/models/attendee.dart';
import 'package:calenfi/domain/models/calendar.dart';
import 'package:calenfi/domain/models/calendar_event.dart';
import 'package:calenfi/domain/models/conference.dart';
import 'package:calenfi/domain/models/enums.dart';
import 'package:calenfi/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

const _link = 'https://teams.microsoft.com/meet/123456789?p=test';
const _account = Account(
  id: 'a',
  displayName: 'Office',
  email: 'a@example.test',
  provider: ProviderType.graph,
);
const _calendar = Calendar(
  id: 'a|work',
  accountId: 'a',
  name: 'Work',
  color: 0,
);
final _event = CalendarEvent(
  id: 'local',
  title: 'Example',
  calendarId: _calendar.id,
  startUtc: DateTime.utc(2026, 1, 1, 14),
  endUtc: DateTime.utc(2026, 1, 1, 15),
  source: const EventSource(accountId: 'a', calendarId: 'a|work'),
  conference: const Conference.pending(ConferenceType.teams, accountId: 'a'),
  attendees: const [Attendee(email: 'guest@example.test')],
);

class _Office implements HttpClientAdapter {
  bool enabled = false;
  String? url;
  bool allowEnable = true;
  bool loseResponse = false;
  bool loseLink = false;
  int creates = 0;
  int invites = 0;
  List attendees = [];
  final calls = <RequestOptions>[];
  Map<String, dynamic> get appointment => {
    'id': 'server',
    'start': {'dateTime': _event.startUtc.toIso8601String()},
    'end': {'dateTime': _event.endUtc.toIso8601String()},
    'subject': _event.title,
    'attendees': attendees,
    'isOnlineMeeting': enabled,
    'onlineMeetingProvider': enabled ? 'teamsForBusiness' : 'unknown',
    'onlineMeeting': url == null ? null : {'joinUrl': url},
    '@odata.etag': 'v2',
    'responseStatus': {'response': 'organizer'},
  };
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    calls.add(options);
    ResponseBody reply(Object data, [int code = 200]) =>
        ResponseBody.fromString(
          jsonEncode(data),
          code,
          headers: {
            Headers.contentTypeHeader: [Headers.jsonContentType],
          },
        );
    final path = options.uri.path;
    if (path.endsWith('/me/calendars')) {
      return reply({
        'value': [
          {'id': 'work', 'name': 'Work'},
        ],
      });
    }
    if (path.endsWith('/calendarView')) {
      return reply({
        'value': [appointment],
      });
    }
    if (options.method == 'POST') {
      creates++;
      return reply(appointment, 201);
    }
    if (!path.endsWith('/events/server')) throw StateError('unexpected path');
    if (options.method == 'PATCH') {
      final body = options.data as Map;
      if (body['isOnlineMeeting'] == true && allowEnable) {
        enabled = true;
        url = _link;
      }
      if (body.containsKey('attendees')) {
        invites++;
        attendees = body['attendees'];
        if (loseLink) url = null;
        if (loseResponse) return reply({}, 503);
      }
    }
    return reply(appointment);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  late _Office office;
  late GraphProvider provider;
  late AppDatabase db;
  late EventRepository events;
  late SyncEngine engine;
  final notices = <bool>[];
  setUp(() async {
    notices.clear();
    office = _Office();
    provider = GraphProvider(
      account: _account,
      dio: Dio()..httpClientAdapter = office,
      token: GraphToken(
        clientId: 'test',
        tenant: 'test',
        refreshToken: 'test',
        accessToken: 'test',
        expiry: DateTime.now().add(const Duration(hours: 1)),
      ),
    );
    db = AppDatabase(NativeDatabase.memory());
    final accounts = AccountRepository(db);
    await accounts.upsertAccount(_account);
    await accounts.upsertCalendars([_calendar]);
    events = EventRepository(db);
    engine = SyncEngine(
      onMeetingResult: (_, confirmed) => notices.add(confirmed),
      registry: ProviderRegistry(
        credentials: CredentialSource.empty(),
        overrideFactory: (_) => provider,
      ),
      accounts: accounts,
      events: events,
    );
  });
  tearDown(() => db.close());

  test(
    'an enabled Teams meeting only needs a read and one guest update',
    () async {
      office.enabled = true;
      office.url = _link;
      final result = await provider.createEvent(_account, _calendar, _event);
      expect(result.conference?.joinUrl, _link);
      expect(office.calls.map((o) => o.method), ['POST', 'GET', 'PATCH']);
      expect((office.calls.last.data as Map).keys, ['attendees']);
    },
  );

  test('losing the link on guest update is not a successful create', () async {
    office.loseLink = true;
    await events.saveAndEnqueue(_event, 'create');
    final failed = await engine.syncAccount(_account);
    expect(failed.ok, isFalse);
    expect((await events.pendingOutbox()).single.eventId, 'a:server');
    expect(office.invites, 1);
    office.url = _link;
    expect((await engine.syncAccount(_account)).ok, isTrue);
    expect(office.creates, 1);
    expect(office.invites, 1);
  });

  test('concurrent local edits survive the Graph draft checkpoint', () async {
    await events.saveAndEnqueue(_event, 'create');
    final job = (await events.pendingOutbox()).single;
    final saved = await provider.createEvent(
      _account,
      _calendar,
      _event,
      onDraft: (draft) async {
        await events.putLocalDirty(_event.copyWith(title: 'New title'));
        await events.rememberDraft(_event.id, draft);
      },
    );
    await events.acknowledgeWrite(job, _event.withLocalId(saved.id), saved);
    expect((await events.getByReference('local'))?.title, 'New title');
    expect((await events.watchWriteState(saved.id).first)?.dirty, isTrue);
    expect(await events.pendingOutbox(), isEmpty);
  });

  test(
    'ordinary appointment returned from POST: repair that ID before inviting',
    () async {
      final result = await provider.createEvent(_account, _calendar, _event);
      expect(result.id, 'a:server');
      expect(result.conference?.joinUrl, _link);
      expect(office.calls.map((o) => o.method), [
        'POST',
        'GET',
        'PATCH',
        'GET',
        'PATCH',
      ]);
      final first = office.calls.first.data as Map;
      expect(first['transactionId'], _event.id);
      expect(first['isOnlineMeeting'], isTrue);
      expect(first['onlineMeetingProvider'], 'teamsForBusiness');
      expect(first.containsKey('attendees'), isFalse);
      expect(
        (office.calls[2].data as Map).keys,
        unorderedEquals(['isOnlineMeeting', 'onlineMeetingProvider']),
      );
      expect((office.calls.last.data as Map).keys, ['attendees']);
      expect(office.calls.last.headers['If-Match'], 'v2');
      expect(office.invites, 1);
    },
  );

  test(
    'missing link keeps one queued create and reuses checkpoint after recovery',
    () async {
      office.allowEnable = false;
      await events.saveAndEnqueue(_event, 'create');
      final failed = await engine.syncAccount(_account);
      expect(failed.ok, isFalse);
      expect(failed.incomingOk, isTrue);
      expect(notices, [false]);
      expect(office.invites, 0);
      expect((await events.pendingOutbox()).single.eventId, 'a:server');
      expect((await events.watchByReference('local').first)?.id, 'a:server');
      expect(
        (await events.getByReference('local'))?.conference?.isReady,
        isFalse,
      );
      office.allowEnable = true;
      final succeeded = await engine.syncAccount(_account);
      expect(succeeded.ok, isTrue, reason: succeeded.error.toString());
      expect(notices, [false, true]);
      expect(office.creates, 1);
      expect(office.invites, 1);
      expect(await events.pendingOutbox(), isEmpty);
      expect(
        (await events.watchByReference('local').first)?.conference?.joinUrl,
        _link,
      );
      expect(await events.getById('local'), isNull);
    },
  );

  test(
    'lost invitation response: no duplicate POST and no repeat invitations',
    () async {
      office.loseResponse = true;
      await events.saveAndEnqueue(_event, 'create');
      expect((await engine.syncAccount(_account)).ok, isFalse);
      expect((await events.pendingOutbox()).single.eventId, 'a:server');
      office.loseResponse = false;
      expect((await engine.syncAccount(_account)).ok, isTrue);
      expect(office.creates, 1);
      expect(office.invites, 1);
    },
  );

  test(
    'isOnlineMeeting alone or a non-Teams URL cannot unlock invitations',
    () async {
      office.enabled = true;
      office.url = 'https://example.test/meet/123';
      await expectLater(
        provider.createEvent(_account, _calendar, _event),
        throwsStateError,
      );
      expect(office.invites, 0);
    },
  );

  test(
    'upgrading an existing appointment returns the real link and preserves its HTML',
    () async {
      final event = _event.withId('server').withLocalId('a:server');
      final result = await provider.updateEvent(_account, event);
      expect(result.conference?.joinUrl, _link);
      expect(office.creates, 0);
      expect(office.invites, 1);
      final edited = await provider.updateEvent(
        _account,
        result.copyWith(title: 'Changed', description: 'truncated preview'),
      );
      expect(edited.conference?.joinUrl, _link);
      for (final request in office.calls.where((o) => o.method == 'PATCH')) {
        expect((request.data as Map).containsKey('body'), isFalse);
      }
    },
  );
}
