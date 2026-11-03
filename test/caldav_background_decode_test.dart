import 'dart:async';
import 'package:calenfi/data/providers/calendar/caldav/caldav_provider.dart';
import 'package:calenfi/domain/models/account.dart';
import 'package:calenfi/domain/models/calendar.dart';
import 'package:calenfi/domain/models/enums.dart';
import 'package:calenfi/domain/providers/calendar_provider.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const account = Account(
    id: 'a',
    provider: ProviderType.caldav,
    displayName: 'A',
    email: 'a@example.test',
  );
  const calendar = Calendar(id: 'a|work', accountId: 'a', name: 'C', color: 0);
  final range = DateRange(DateTime.utc(2026, 11, 1), DateTime.utc(2026, 12, 1));
  test(
    'background decoder yields UI event loop and initializes timezone data',
    () async {
      var uiRan = false;
      Timer.run(() => uiRan = true);
      const xml =
          '''<d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      <d:response><d:href>/event.ics</d:href><d:propstat><d:prop>
      <c:calendar-data>BEGIN:VCALENDAR
BEGIN:VEVENT
UID:weekly
SUMMARY:Test
DTSTART;TZID=Europe/Moscow:20261103T120000
DTEND;TZID=Europe/Moscow:20261103T130000
RRULE:FREQ=DAILY;COUNT=3
END:VEVENT
END:VCALENDAR
      </c:calendar-data></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
      </d:multistatus>''';
      final events = await CalDavProvider.decodeReportInBackground(
        xml,
        account,
        calendar,
        range,
      );
      expect(uiRan, isTrue);
      expect(events.length, 3);
      expect(events.first.startUtc, DateTime.utc(2026, 11, 3, 9));
      expect(events.first.endUtc, DateTime.utc(2026, 11, 3, 10));
    },
  );
  test(
    'malformed background response fails instead of erasing cached meetings',
    () async {
      await expectLater(
        CalDavProvider.decodeReportInBackground(
          '<bad>',
          account,
          calendar,
          range,
        ),
        throwsA(isA<Exception>()),
      );
    },
  );
}
