/// 注销名单：注销了的账号编号和时间，防止从备份恢复时把账号带回来。
///
/// 单独一个文件，不在账号库里：库会被备份换掉，名单不能跟着退回去。每行「编号<Tab>秒」，没有邮箱、昵称和它们的散列。
library;

import 'dart:io';

typedef MoDeletedAccount = ({String uid, int at});

class MoDeletedList {
  /// [file] 为 null 时只在内存里（测试用）。文件不在就建一个空的。
  MoDeletedList(this.file) {
    if (file != null && !file!.existsSync()) _save(const []);
  }

  static const fileName = 'deleted.txt';

  final File? file;
  List<MoDeletedAccount> _memory = const [];

  /// 有一行读不懂就抛 [FormatException]：少删一个比停下来更糟。
  List<MoDeletedAccount> read() {
    final f = file;
    if (f == null) return _memory;
    return [
      for (final line in f.readAsLinesSync())
        if (line.isNotEmpty) _parse(line),
    ];
  }

  static MoDeletedAccount _parse(String line) {
    final parts = line.split('\t');
    final at = parts.length == 2 ? int.tryParse(parts[1]) : null;
    if (at == null || !_uid.hasMatch(parts[0])) throw const FormatException('注销名单里有一行读不懂');
    return (uid: parts[0], at: at);
  }

  static final _uid = RegExp(r'^[A-Za-z0-9_-]{22}$');

  void add(String uid, int at) => _save([...read(), (uid: uid, at: at)]);

  void remove(String uid) => _keep((d) => d.uid != uid);

  /// 删掉 [before] 以前注销的：那时的备份都没有了。
  void prune(int before) => _keep((d) => d.at >= before);

  void _keep(bool Function(MoDeletedAccount d) test) {
    final all = read();
    final kept = all.where(test).toList();
    if (kept.length != all.length) _save(kept);
  }

  /// 整个写到旁边再换上去，中途断电也不会留下半行。
  void _save(List<MoDeletedAccount> all) {
    final f = file;
    if (f == null) {
      _memory = all;
      return;
    }
    File('${f.path}.new')
      ..writeAsStringSync([for (final d in all) '${d.uid}\t${d.at}\n'].join(), flush: true)
      ..renameSync(f.path);
  }
}
