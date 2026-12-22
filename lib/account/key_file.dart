/// 钥匙文件（账号主钥匙、发信钥匙）的权限。
library;

import 'dart:io';

/// 属主和组以外的用户不能读、写、执行。
bool moKeyModeOk(int mode) => mode & 7 == 0;

/// 权限不对时说哪里不对，对的回 null。[mode] 不给就读文件的；Windows 没有这种权限位，不查。
String? moKeyFileProblem(File file, {int? mode}) {
  if (mode == null && Platform.isWindows) return null;
  return moKeyModeOk(mode ?? file.statSync().mode) ? null : '${file.path} 别的用户也能读写，改成 640（root:moduo）';
}
