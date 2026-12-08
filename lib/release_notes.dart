/// Change this ID only when a release has something useful to announce.
/// Patch builds and time passing do not make the announcement appear again.
const relayFeatureReleaseId = '2026-12-baby-time-review';
const relayFeatureReleaseVersion = '1.20.1';

class RelayReleaseNote {
  const RelayReleaseNote(this.title, this.detail, {this.androidOnly = false});
  final String title;
  final String detail;
  final bool androidOnly;
}

const relayReleaseNotes = [
  RelayReleaseNote(
    'Baby Time keeps going',
    'Start Baby Time without creating a scheduled shift or handoff. Missing a three-hour reminder no longer stops childcare tracking. Baby Time continues until you end it or it reaches the 18-hour maximum.',
  ),
  RelayReleaseNote(
    'Choose when care ended',
    'After a missed check-in, Relay asks if you are still caring or when you finished. A check-in time is only a suggestion; confirm it or choose the actual time.',
  ),
  RelayReleaseNote(
    'Recover a timer cut short',
    'Review the latest automatically stopped Baby Time. If care continued and the session is under 18 hours, you can explicitly include the missing time and continue.',
  ),
  RelayReleaseNote(
    'Clearer Android check-ins',
    'Childcare notifications explain that the timer keeps recording. Work Time and interruptions keep their existing response deadlines.',
    androidOnly: true,
  ),
];
