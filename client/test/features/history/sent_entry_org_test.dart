// The acting context recorded on a sent entry (M-org-1a item 5).
//
// Before this field a member's own device could not tell you which of
// their sends had gone to the firm — the server knew (`transfers.org_id`
// decides billing and who sees it in the org's activity) and the person
// who made the send did not. A record that cannot answer "was this one
// mine?" is not much of a record.
//
// Two properties are load-bearing and both are pinned here:
//
//   - entries written BEFORE the field existed read back as null, not as
//     a crash and not as some invented org. Claiming an old personal
//     send was made for a firm would be inventing history.
//   - a personal send stores no key at all, so the file does not grow a
//     null for every entry and an absent key keeps one meaning.
import 'package:flutter_test/flutter_test.dart';

import 'package:nduzem/features/history/transfer_history_entry.dart';

void main() {
  SentHistoryEntry sent({String? orgName}) => SentHistoryEntry(
        transferId: 't-1',
        timestamp: DateTime.utc(2027, 1, 1, 9),
        filename: 'statement.pdf',
        sizeBytes: 2048,
        mode: 'app',
        recipientLabel: 'alice@firm.example',
        maxDownloads: 1,
        hasPassword: false,
        orgName: orgName,
      );

  test('an org send round-trips the name it was sent under', () {
    final json = sent(orgName: 'Rickert LLP').toJson();
    expect(json['org_name'], 'Rickert LLP');

    final back = TransferHistoryEntry.fromJson(json);

    expect(back, isA<SentHistoryEntry>());
    expect((back! as SentHistoryEntry).orgName, 'Rickert LLP');
  });

  test('a personal send writes no org key at all', () {
    final json = sent().toJson();

    expect(json.containsKey('org_name'), isFalse);
    expect(
      (TransferHistoryEntry.fromJson(json)! as SentHistoryEntry).orgName,
      isNull,
    );
  });

  test('an entry written before the field existed reads back as personal, '
      'not as a crash', () {
    // Exactly the shape on disk for every send made before item 5.
    final legacy = <String, dynamic>{
      'kind': 'sent',
      'transfer_id': 't-0',
      'timestamp': '2026-12-01T10:00:00.000Z',
      'filename': 'old.pdf',
      'size_bytes': 10,
      'mode': 'link',
      'recipient_label': null,
      'max_downloads': 3,
      'has_password': false,
    };

    final back = TransferHistoryEntry.fromJson(legacy);

    expect(back, isA<SentHistoryEntry>());
    expect((back! as SentHistoryEntry).orgName, isNull);
  });

  test('the name is recorded as it stood, so a later rename cannot rewrite '
      'the receipt', () {
    // Deliberately the NAME and not the id: this is a receipt, nothing
    // joins on it, and an id would mean nothing to the person reading
    // their own history. The consequence is that a renamed org leaves
    // old entries saying what the sender was actually told at the time,
    // which is the correct behaviour for a receipt.
    final json = sent(orgName: 'Rickert LLP').toJson();
    final back = TransferHistoryEntry.fromJson(json)! as SentHistoryEntry;

    expect(back.orgName, 'Rickert LLP');
    expect(json.containsKey('org_id'), isFalse);
  });
}
