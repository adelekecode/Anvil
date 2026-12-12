/// How long ago something was, in the words people use for it.
///
/// Counted in calendar days rather than hours: at 9 a.m., something from 11
/// p.m. was "yesterday", not "10 hours ago".
String daysAgo(DateTime when, {DateTime? now}) {
  final today = now ?? DateTime.now();
  // In UTC, so a day the clocks changed is still one day long.
  final days = DateTime.utc(today.year, today.month, today.day)
      .difference(DateTime.utc(when.year, when.month, when.day))
      .inDays;
  // Phones get their clocks corrected, so "the future" happens.
  if (days <= 0) return 'today';
  if (days == 1) return 'yesterday';
  if (days < 7) return '$days days ago';
  final date = '${when.day} ${_months[when.month - 1]}';
  return when.year == today.year ? date : '$date ${when.year}';
}

const _months = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', //
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
];
