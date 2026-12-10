import 'package:PiliPlus/models/common/account_type.dart';
import 'package:hive_ce/hive.dart';

class AccountTypeAdapter extends TypeAdapter<AccountType?> {
  @override
  final int typeId = 10;

  /// 上一版将独立进度角色存为 4，读取时跳过，避免误设为主账号。
  @override
  AccountType? read(BinaryReader reader) =>
      AccountType.values.elementAtOrNull(reader.readByte());

  @override
  void write(BinaryWriter writer, covariant AccountType obj) {
    writer.writeByte(obj.index);
  }

  @override
  int get hashCode => typeId.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AccountTypeAdapter &&
          runtimeType == other.runtimeType &&
          typeId == other.typeId;
}
