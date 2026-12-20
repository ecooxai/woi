import 'package:flutter/material.dart';

import '../../core/responses/request_timing.dart';
import '../theme.dart';

/// Where the time went: for each request to a model how long sending its data
/// (with the image) took, when the first reply came, and the whole.
class RequestTimings extends StatelessWidget {
  const RequestTimings({super.key, required this.requests, this.ran, this.color});
  final List<RequestTiming> requests;

  /// Run time of the tool these requests belong to, once it ended.
  final Duration? ran;
  final Color? color;

  @override
  Widget build(BuildContext context) => Text(
    requestTimingLines(requests, ran: ran).join('\n'),
    style: mono(11.5, color: color ?? WoiColors.textDim),
  );
}

List<String> requestTimingLines(List<RequestTiming> requests, {Duration? ran}) {
  // The request that chose the call ends where the tool starts.
  final chose = requests.where((r) => r.purpose == RequestTiming.chose).firstOrNull?.total;
  return [
    for (final request in requests) ...[
      [
        if (request.model.isNotEmpty) request.model else 'Model',
        ?request.effort,
        if (request.purpose == RequestTiming.chose) 'chose this call',
        if (request.failed) 'failed',
      ].join(' · '),
      '  ${requestTimingText(request)}',
    ],
    if (ran != null) ...[
      'Tool ran  ${_seconds(ran)}',
      if (chose != null) 'Total     ${_seconds(chose + ran)} from request to result',
    ],
  ];
}

String requestTimingText(RequestTiming request) {
  final size = request.imageBytes > 0
      ? '${_size(request.bytes)} (image ${_size(request.imageBytes)})'
      : _size(request.bytes);
  return [
    if (request.connect case final Duration connect) 'connected ${_seconds(connect)}',
    if (request.bytes > 0)
      'sent $size${request.send == null ? '' : ' in ${_seconds(request.send!)}'}'
          '${request.early ? ' ahead' : ''}',
    if (request.firstReply case final Duration first) 'first reply ${_seconds(first)}',
    if (request.total case final Duration total) 'total ${_seconds(total)}',
  ].join(' · ');
}

String _seconds(Duration d) => '${(d.inMicroseconds / Duration.microsecondsPerSecond).toStringAsFixed(2)} s';

String _size(int bytes) => bytes < 1000
    ? '$bytes B'
    : bytes < 1000 * 1000
    ? '${(bytes / 1000).round()} KB'
    : '${(bytes / 1e6).toStringAsFixed(1)} MB';
