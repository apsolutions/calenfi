import '../../domain/models/account.dart';
import '../../domain/models/calendar.dart';
import '../../domain/models/enums.dart';
import '../../data/secure/credential_source.dart';
import '../../domain/providers/yandex_caldav.dart';

class ConferenceOption {
  const ConferenceOption(this.type, this.accountId, this.account, this.service);
  final ConferenceType type;
  final String? accountId;
  final String account;
  final String service;
  String get key => '${type.name}|${accountId ?? ''}';
}

List<ConferenceOption> conferenceOptions(
  String? calendarId,
  List<Calendar> calendars,
  List<Account> accounts,
  CredentialSource creds,
) {
  final native = yandexTelemostAccountForCalendar(
    calendarId: calendarId,
    calendars: calendars,
    accounts: accounts,
  );
  return [
    for (final a in accounts)
      if (a.provider == ProviderType.graph)
        ConferenceOption(ConferenceType.teams, a.id, a.email, 'Teams')
      else if (a.provider == ProviderType.google)
        ConferenceOption(ConferenceType.meet, a.id, a.email, 'Meet'),
    if (native != null)
      ConferenceOption(
        ConferenceType.telemost,
        native.id,
        native.email,
        'Telemost',
      ),
    if (creds.zoomClientId != null)
      const ConferenceOption(ConferenceType.zoom, null, 'Zoom', 'Zoom'),
    if (native == null && creds.telemostToken != null)
      const ConferenceOption(
        ConferenceType.telemost,
        null,
        'Telemost',
        'Telemost',
      ),
  ];
}

/// Returns the Yandex account that owns the selected calendar and can ask the
/// CalDAV server to create Telemost natively.
///
/// Matching by account id (not by e-mail domain or display name) keeps the
/// option scoped to the exact calendar account. This is important for Yandex
/// 360 organisation addresses such as `owner@company.example`.
Account? yandexTelemostAccountForCalendar({
  required String? calendarId,
  required List<Calendar> calendars,
  required List<Account> accounts,
}) {
  String? accountId;
  for (final calendar in calendars) {
    if (calendar.id == calendarId) {
      accountId = calendar.accountId;
      break;
    }
  }
  if (accountId == null) return null;
  for (final account in accounts) {
    if (account.id == accountId && isYandexCalDavAccount(account)) {
      return account;
    }
  }
  return null;
}
