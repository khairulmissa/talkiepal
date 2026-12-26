import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';

/// Report dates are calendar days in Malaysia (UTC+08:00).
/// An empty range means all available records. The end date is inclusive.
class ReportPeriod {
  final DateTime? from;
  final DateTime? to;

  const ReportPeriod.all() : from = null, to = null;

  ReportPeriod.between(DateTime start, DateTime end)
      : from = DateTime(start.year, start.month, start.day),
        to = DateTime(end.year, end.month, end.day) {
    if (to!.isBefore(from!)) {
      throw ArgumentError('End date cannot be earlier than start date.');
    }
  }

  static DateTime malaysiaTime(DateTime instant) =>
      instant.toUtc().add(const Duration(hours: 8));

  static String _day(DateTime date) =>
      '${date.day.toString().padLeft(2, '0')}/'
      '${date.month.toString().padLeft(2, '0')}/${date.year}';

  static String formatInstant(DateTime instant) => _day(malaysiaTime(instant));

  String get label =>
      from == null ? 'All time' : '${_day(from!)} - ${_day(to!)} (MYT)';

  DateTime _boundary(DateTime day, {int extraDays = 0}) =>
      DateTime.utc(day.year, day.month, day.day + extraDays)
          .subtract(const Duration(hours: 8));

  /// Filter on the same timestamp field used when saving the source records.
  /// Use an exclusive next-day boundary so the last selected day is included.
  Query<Map<String, dynamic>> apply(
    Query<Map<String, dynamic>> query,
    String timestampField,
  ) {
    if (from == null || to == null) return query;
    return query
        .where(timestampField,
            isGreaterThanOrEqualTo: Timestamp.fromDate(_boundary(from!)))
        .where(timestampField,
            isLessThan: Timestamp.fromDate(_boundary(to!, extraDays: 1)));
  }
}

enum _PeriodOption { all, week, month, custom }

/// Returns null if the user closes either picker without confirming.
Future<ReportPeriod?> selectReportPeriod(BuildContext context) async {
  final mytNow = ReportPeriod.malaysiaTime(DateTime.now());
  final today = DateTime(mytNow.year, mytNow.month, mytNow.day);
  final firstOfMonth = DateTime(today.year, today.month, 1);
  final option = await showDialog<_PeriodOption>(
    context: context,
    builder: (dialogContext) => SimpleDialog(
      title: const Text('Generate Progress Report'),
      children: [
        const Padding(
          padding: EdgeInsets.fromLTRB(24, 0, 24, 8),
          child: Text('Select report period (Malaysia time).'),
        ),
        SimpleDialogOption(
          onPressed: () => Navigator.pop(dialogContext, _PeriodOption.all),
          child: const Text('All Time'),
        ),
        SimpleDialogOption(
          onPressed: () => Navigator.pop(dialogContext, _PeriodOption.week),
          child: const Text('Last 7 Days'),
        ),
        SimpleDialogOption(
          onPressed: () => Navigator.pop(dialogContext, _PeriodOption.month),
          child: const Text('This Month'),
        ),
        SimpleDialogOption(
          onPressed: () => Navigator.pop(dialogContext, _PeriodOption.custom),
          child: const Text('Custom Date Range'),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
        ),
      ],
    ),
  );
  if (option == null || !context.mounted) return null;
  switch (option) {
    case _PeriodOption.all:
      return const ReportPeriod.all();
    case _PeriodOption.week:
      return ReportPeriod.between(
          DateTime(today.year, today.month, today.day - 6), today);
    case _PeriodOption.month:
      return ReportPeriod.between(firstOfMonth, today);
    case _PeriodOption.custom:
      final range = await showDateRangePicker(
        context: context,
        firstDate: DateTime(2020),
        lastDate: today,
        currentDate: today,
        initialDateRange: DateTimeRange(start: firstOfMonth, end: today),
        helpText: 'Choose From Date and To Date',
        saveText: 'Generate',
        builder: (context, child) => Theme(
          data: Theme.of(context).copyWith(
            colorScheme: Theme.of(context).colorScheme.copyWith(
              primary: const Color(0xFF8154AA),
              onPrimary: Colors.white,
            ),
          ),
          child: child!,
        ),
      );
      if (range == null) return null;
      return ReportPeriod.between(range.start, range.end);
  }
}
