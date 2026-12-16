/// Run as its own process by jobs_test.dart: tries to take `jobs.lock` in the given home and
/// prints `got` or `busy`. The lock only has to keep separate processes apart (each job runs as
/// its own process), and on Linux a second try from the same process would succeed anyway.
library;

import 'dart:io';

import 'package:moduo_server/jobs/home.dart';

void main(List<String> args) {
  final lock = MoJobLock.tryAcquire(MoHome(Directory(args.single)));
  stdout.write(lock == null ? 'busy' : 'got');
  lock?.release();
}
