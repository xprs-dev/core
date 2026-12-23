import 'dart:async';
import 'dart:isolate';

import 'work_in_hand.dart';

/// Runs `fn(arg)` on a new isolate and returns its result.
Future<R> offThread<Q, R>(FutureOr<R> Function(Q) fn, Q arg,
        {String? debugLabel}) =>
    WorkInHand.run(
        debugLabel ?? _name(fn),
        () => _run(fn, arg, debugLabel ?? 'offThread'));

// Apart, so that what is sent to the isolate holds nothing but [fn] and [arg].
Future<R> _run<Q, R>(FutureOr<R> Function(Q) fn, Q arg, String label) =>
    Isolate.run(() => fn(arg), debugName: label);

/// The function's own name, where the closure still says it.
String _name(Function f) =>
    RegExp("Function '([^'@]+)").firstMatch('$f')?[1] ?? 'offThread';
