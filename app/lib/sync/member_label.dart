import '../data/database/app_database.dart';

/// 成员显示规则（协议 4.3）：当前登录用户自己的成员显示「我」，
/// 对方的成员显示服务端下发的显示名（如「团子」）。未登录时保持本机成员名。
String memberDisplayName(Member? member, String? myMemberUuid) {
  if (member == null) return '未指定';
  if (myMemberUuid != null && myMemberUuid.isNotEmpty && member.uuid == myMemberUuid) {
    return '我';
  }
  return member.name;
}

/// 记账人标签：「我记」/「团子记」。
String memberRecorderLabel(Member? member, String? myMemberUuid) =>
    '${memberDisplayName(member, myMemberUuid)}记';

/// 小头像里显示的文字：自己显示「我」，对方显示成员名首字。
String memberAvatarName(Member? member, String? myMemberUuid) {
  if (member == null) return '?';
  return memberDisplayName(member, myMemberUuid);
}
