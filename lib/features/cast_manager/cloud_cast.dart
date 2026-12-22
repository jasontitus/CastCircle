import '../../data/models/cast_member_model.dart';

/// One row of the roster service. [row] carries the full contract only when
/// the caller already belongs to the production.
CastMemberModel castMemberFromCloud(
  String productionId,
  Map<String, dynamic> row,
) => CastMemberModel(
  id: row['id'] as String,
  productionId: productionId,
  userId: row['user_id'] as String?,
  characterName: row['character_name'] as String? ?? '',
  displayName: row['display_name'] as String? ?? '',
  contactInfo: row['contact_info'] as String?,
  role: CastRole.fromString(row['role'] as String? ?? 'actor'),
  invitedAt: DateTime.tryParse(row['invited_at'] as String? ?? ''),
  joinedAt: DateTime.tryParse(row['joined_at'] as String? ?? ''),
);

/// Every character [userId] plays. One person can hold several parts, one
/// cast row each, and an organizer's own row may name no character at all.
List<String> partsHeldBy(String? userId, Iterable<CastMemberModel> cast) =>
    userId == null
    ? const []
    : {
        for (final member in cast)
          if (member.userId == userId && member.characterName.isNotEmpty)
            member.characterName,
      }.toList();

/// Whether two cast rows are the same person. An invitation has no user id
/// until it is claimed, so the name the organizer typed has to do until then.
bool isSamePerson(CastMemberModel a, CastMemberModel b) {
  if (a.userId != null && b.userId != null) return a.userId == b.userId;
  final name = a.displayName.trim().toLowerCase();
  return name.isNotEmpty && name == b.displayName.trim().toLowerCase();
}
