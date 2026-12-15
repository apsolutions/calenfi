import 'package:calenfi/data/local/db/database.dart' show AppDatabase;
import 'package:calenfi/data/providers/calendar/google/google_provider.dart';
import 'package:calenfi/data/providers/calendar/google/google_token.dart';
import 'package:calenfi/data/providers/conference/conference_provisioner.dart';
import 'package:calenfi/data/repositories/event_repository.dart';
import 'package:calenfi/data/secure/credential_source.dart';
import 'package:calenfi/domain/models/account.dart';
import 'package:calenfi/domain/models/attendee.dart';
import 'package:calenfi/domain/models/calendar.dart';
import 'package:calenfi/domain/models/calendar_event.dart';
import 'package:calenfi/domain/models/conference.dart';
import 'package:calenfi/domain/models/enums.dart';
import 'package:calenfi/services/conference_parser.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

const account = Account(
  id: 'g',
  displayName: 'Google',
  provider: ProviderType.google,
  email: 'test@example.test',
);
const calendar = Calendar(
  id: 'g|c',
  accountId: 'g',
  name: 'Calendar',
  color: 1,
);
final event = CalendarEvent(
  id: 'local',
  calendarId: calendar.id,
  title: 'Test',
  startUtc: DateTime.utc(2027, 1, 1, 10),
  endUtc: DateTime.utc(2027, 1, 1, 11),
  source: const EventSource(accountId: 'g', calendarId: 'g|c'),
  attendees: const [Attendee(email: 'guest@example.test')],
  conference: const Conference.pending(ConferenceType.meet, accountId: 'g'),
);
const meet = 'https://meet.google.com/abc-defg-hij';
const zoom = 'https://eu01web.zoom.us/j/123456789?pwd=value';

GoogleProvider provider(Dio dio) => GoogleProvider(
  account: account,
  dio: dio,
  token: GoogleToken(
    clientId: 'test',
    clientSecret: 'test',
    refreshToken: 'test',
    tokenUri: 'test',
    accessToken: 'test',
    expiry: DateTime.now().add(const Duration(hours: 1)),
  ),
);
void main() {
  test(
    'Meet waits through pending, checks video endpoint and adds guests only once',
    () async {
      final dio = Dio();
      var reads = 0;
      var posts = 0;
      var invites = 0;
      String? id;
      List guests = [];
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            if (request.method == 'POST') {
              posts++;
              expect(request.queryParameters['conferenceDataVersion'], '1');
              expect(request.data['attendees'], isNull);
              id = request.data['id'];
              expect(id, matches(r'^[a-v0-9]{5,}$'));
            } else if (request.method == 'GET') {
              reads++;
            } else if (request.method == 'PATCH') {
              expect(reads, greaterThanOrEqualTo(2));
              invites++;
              guests = request.data['attendees'];
            }
            handler.resolve(
              Response(
                requestOptions: request,
                statusCode: 200,
                data: <String, dynamic>{
                  'id': id,
                  'etag': 'e',
                  'attendees': guests,
                  'conferenceData': {
                    'createRequest': {
                      'status': {
                        'statusCode': reads < 2 ? 'pending' : 'success',
                      },
                    },
                    'entryPoints': [
                      {'entryPointType': 'video', 'uri': meet},
                    ],
                  },
                },
              ),
            );
          },
        ),
      );
      final api = provider(dio);
      late CalendarEvent draft;
      final result = await api.createEvent(
        account,
        calendar,
        event,
        onDraft: (d) async {
          draft = d;
        },
      );
      expect(result.conference?.readyUrl, meet);
      expect(draft.conference?.isReady, false);
      await api.createEvent(account, calendar, draft);
      expect(posts, 1);
      expect(invites, 1);
    },
  );

  test(
    'Meet failure cannot be hidden by a stale link or a 200 response',
    () async {
      final dio = Dio();
      final verbs = <String>[];
      String? id;
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            verbs.add(request.method);
            id ??= request.data['id'];
            handler.resolve(
              Response(
                requestOptions: request,
                statusCode: 200,
                data: <String, dynamic>{
                  'id': id,
                  'hangoutLink': meet,
                  'conferenceData': {
                    'createRequest': {
                      'status': {'statusCode': 'failure'},
                    },
                  },
                },
              ),
            );
          },
        ),
      );
      await expectLater(
        provider(dio).createEvent(account, calendar, event),
        throwsStateError,
      );
      expect(verbs, ['POST', 'GET']);
    },
  );

  test(
    'Meet edit must request and re-read a call before sending guests',
    () async {
      final dio = Dio();
      var enabled = false;
      List guests = [];
      final verbs = <String>[];
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (r, h) {
            verbs.add(r.method);
            if (r.method == 'PATCH') {
              if (r.data['conferenceData'] != null) {
                expect(r.data['attendees'], isNull);
                enabled = true;
              } else {
                expect(enabled, true);
                guests = r.data['attendees'];
              }
            }
            h.resolve(
              Response(
                requestOptions: r,
                statusCode: 200,
                data: <String, dynamic>{
                  'id': 'remote',
                  'etag': 'version',
                  'attendees': guests,
                  if (enabled) 'hangoutLink': meet,
                },
              ),
            );
          },
        ),
      );
      final e = event.copyWith(
        source: event.source.copyWith(providerEventId: 'remote'),
      );
      expect(
        (await provider(dio).updateEvent(account, e)).conference?.readyUrl,
        meet,
      );
      expect(verbs, ['GET', 'PATCH', 'GET', 'PATCH', 'GET']);
    },
  );

  test(
    'Zoom link survives a failed write without showing premature success',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final repo = EventRepository(db);
      final pending = event.copyWith(
        conference: const Conference.pending(ConferenceType.zoom),
      );
      await repo.saveAndEnqueue(pending, 'create');
      final job = (await repo.pendingOutbox()).single.id;
      final dio = Dio();
      var rooms = 0;
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (r, h) {
            final oauth = r.uri.path.contains('oauth');
            if (!oauth) rooms++;
            h.resolve(
              Response(
                requestOptions: r,
                statusCode: 200,
                data: <String, dynamic>{
                  if (oauth) 'access_token': 'test' else 'join_url': zoom,
                },
              ),
            );
          },
        ),
      );
      final p = ConferenceProvisioner(
        dio: dio,
        credentials: CredentialSource.fromMap(const {
          'ZOOM_ACCOUNT_ID': 'test',
          'ZOOM_CLIENT_ID': 'test',
          'ZOOM_CLIENT_SECRET': 'test',
        }),
      );
      Future<CalendarEvent> prepare() => p.ensure(
        pending,
        target: account,
        allAccounts: [account],
        events: repo,
        job: job,
      );
      final first = await prepare();
      expect((await repo.getById(event.id))!.conference!.isReady, false);
      final second = await prepare();
      expect(rooms, 1);
      expect(second.conference?.joinUrl, first.conference?.joinUrl);
      final conf = second.conference as ProvisionedConference;
      expect(() => conf.verifyBody('link: ${zoom}truncated'), throwsStateError);
      conf.verifyBody('link: $zoom\nNotes');
      expect(
        () => p.verifyWrite(pending, pending),
        throwsA(isA<ConferenceUnavailableException>()),
      );
      p.verifyWrite(pending, second);
    },
  );

  test(
    'A different service, empty link or spoofed host cannot confirm a room',
    () {
      for (final type in ConferenceType.values) {
        expect(confirmedJoinUrl(type, ' '), isNull);
        expect(confirmedJoinUrl(type, 'https://evilzoom.us/j/123'), isNull);
        if (type != ConferenceType.zoom) {
          expect(confirmedJoinUrl(type, zoom), isNull);
        }
      }
      expect(
        confirmedJoinUrl(ConferenceType.meet, 'https://meet.google.com/'),
        isNull,
      );
      expect(
        confirmedJoinUrl(ConferenceType.zoom, 'http://zoom.us/j/123'),
        isNull,
      );
    },
  );
}
