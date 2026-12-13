import '../models/account.dart';
import '../models/calendar_event.dart';
import '../models/enums.dart';

/// Canonical CalDAV endpoint used by Yandex Calendar, including Yandex 360
/// accounts on organisation domains (for example `user@example.org`).
const yandexCalDavHost = 'caldav.yandex.ru';

/// Whether [account] is backed by Yandex Calendar rather than an arbitrary
/// CalDAV server.
///
/// The e-mail domain is deliberately irrelevant: Yandex 360 business users
/// normally have an organisation address. A missing host means Yandex too,
/// because the CalDAV provider uses [yandexCalDavHost] as its default.
bool isYandexCalDavAccount(Account? account) {
  if (account == null || account.provider != ProviderType.caldav) return false;
  final configured = account.config.caldavHost?.trim().toLowerCase();
  if (configured == null || configured.isEmpty) return true;
  final host = configured.endsWith('.')
      ? configured.substring(0, configured.length - 1)
      : configured;
  return host == yandexCalDavHost;
}

/// A writable personal calendar does not imply ownership of its invitations.
/// A local appointment without an ORGANIZER must remain editable.
String? yandexGuestOrganizer(Account? account, CalendarEvent event) {
  if (!isYandexCalDavAccount(account) ||
      account!.id != event.source.accountId ||
      event.myResponse == ResponseStatus.organizer) {
    return null;
  }
  final host = event.attendees.where((a) => a.isOrganizer).firstOrNull;
  final email = host?.email.trim() ?? '';
  return email.isEmpty || email.toLowerCase() == account.email.trim().toLowerCase()
      ? null
      : email;
}

/// Used for both iCalendar properties and a single mailto recipient. No
/// address lists, URI query parameters, percent escapes or header delimiters.
bool isGuestMailbox(String value) =>
    RegExp(r"^[a-zA-Z0-9_+.'-]+@[a-zA-Z0-9.-]+$").hasMatch(value);
