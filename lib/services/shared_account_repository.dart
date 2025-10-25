import 'package:cloud_firestore/cloud_firestore.dart';
import 'local_receipt_service.dart';

class SharedAccountRepository {
  final _db = FirebaseFirestore.instance;
  final String accountId; // shared BudgetBuddy account number/id
  final String uid; // current user uid

  SharedAccountRepository({required this.accountId, required this.uid});

  // Collection paths
  CollectionReference<Map<String, dynamic>> get _accounts =>
      _db.collection('accounts');

  DocumentReference<Map<String, dynamic>> get _accountDoc =>
      _accounts.doc(accountId);

  CollectionReference<Map<String, dynamic>> get _expensesCol =>
      _accountDoc.collection('expenses');

  CollectionReference<Map<String, dynamic>> get _savingsCol =>
      _accountDoc.collection('savings');

  CollectionReference<Map<String, dynamic>> get _billsCol =>
      _accountDoc.collection('bills');
  // OR collection mirrors 'savings' semantics
  CollectionReference<Map<String, dynamic>> get _orCol =>
      _accountDoc.collection('or');

  CollectionReference<Map<String, dynamic>> get _customTabsCol =>
      _accountDoc.collection('customTabs');

  CollectionReference<Map<String, dynamic>> get _membersCol =>
      _accountDoc.collection('members');

  DocumentReference<Map<String, dynamic>> get _metaDoc =>
      _accountDoc.collection('meta').doc('config');

  CollectionReference<Map<String, dynamic>> get _joinRequestsCol =>
      _accountDoc.collection('joinRequests');

  // Audit trail for join requests (history of requested/denied/approved)
  CollectionReference<Map<String, dynamic>> get _joinRequestsAuditCol =>
      _accountDoc.collection('joinRequestsAudit');

  // Account doc stream
  Stream<Map<String, dynamic>?> accountStream() {
    return _accountDoc.snapshots().map((d) => d.data());
  }

  // Toggle joint flag
  Future<void> setIsJoint(bool value) async {
    await _accountDoc.set({
      'isJoint': value,
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }

  // Quick fetches
  Future<Map<String, dynamic>?> getAccountOnce() async {
    final snap = await _accountDoc.get();
    return snap.data();
  }

  Future<bool> isAccountJoint() async {
    final d = await getAccountOnce();
    return (d?['isJoint'] as bool?) ?? false;
  }

  // Request email verification to join this account. This writes a joinRequests doc
  // which a backend (Cloud Function/Extension) can use to send an email to the owner.
  Future<void> requestJoinVerification({
    String? displayName,
    String? email,
  }) async {
    final jr = _joinRequestsCol.doc(uid);
    try {
      await jr.set({
        'uid': uid,
        'displayName': displayName,
        'email': email,
        'status': 'pending',
        'createdAt': FieldValue.serverTimestamp(),
        'lastUpdatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));

      // Audit: log request
      try {
        await _joinRequestsAuditCol.add({
          'action': 'requested',
          'requestUid': uid,
          if (displayName != null) 'displayName': displayName,
          if (email != null) 'email': email,
          'at': FieldValue.serverTimestamp(),
        });
      } catch (_) {}
      // Best-effort: enqueue client-side inbox items so owners/members see a local notification
      // This works even without Cloud Functions deployed.
      try {
        final acc = await _accountDoc.get();
        final data = acc.data() ?? <String, dynamic>{};
        final ownerUid = (data['createdBy'] as String?) ?? '';
        final members = List<String>.from(
          (data['members'] as List?) ?? const [],
        );
        final targets = <String>{};
        if (ownerUid.isNotEmpty) targets.add(ownerUid);
        targets.addAll(members);
        targets.remove(uid); // don't notify requester
        for (final t in targets) {
          try {
            await _db.collection('users').doc(t).collection('inbox').add({
              'type': 'join_request',
              'accountId': accountId,
              'requestUid': uid,
              'title': 'Join request received',
              'body':
                  '${displayName ?? email ?? uid} requested to join $accountId.',
              'acknowledged': false,
              'createdAt': FieldValue.serverTimestamp(),
            });
          } catch (_) {}
        }
      } catch (_) {}
    } on FirebaseException catch (e) {
      // Fallback: write to a global collection so Cloud Functions can still send an email
      if (e.code == 'permission-denied') {
        await _db.collection('joinRequests').add({
          'accountId': accountId,
          'uid': uid,
          'displayName': displayName,
          'email': email,
          'status': 'pending',
          'createdAt': FieldValue.serverTimestamp(),
          'lastUpdatedAt': FieldValue.serverTimestamp(),
        });
      } else {
        rethrow;
      }
    }
  }

  // Read owner metadata (createdByEmail, createdBy) for UX/verification messaging
  Future<Map<String, dynamic>?> getAccountMetaOnce() async {
    final snap = await _accountDoc.get();
    return snap.data();
  }

  // Ensure account exists and upsert current user as a member via subdoc (client-allowed)
  // Avoid updating the root account doc to prevent owner-only restrictions.
  Future<void> ensureMembership({String? displayName, String? email}) async {
    // Confirm account exists (allowed by rules: allow get on accounts)
    try {
      final accountSnap = await _accountDoc.get();
      if (!accountSnap.exists) {
        throw StateError('Account not found.');
      }
    } catch (_) {
      // If we cannot verify existence due to transient issues, proceed best-effort
    }

    // Resolve missing displayName/email from users/<uid> if possible
    try {
      if ((displayName == null || displayName.isEmpty) ||
          (email == null || email.isEmpty)) {
        final userDoc = await _db.collection('users').doc(uid).get();
        final u = userDoc.data();
        if (u != null) {
          displayName = (displayName == null || displayName.isEmpty)
              ? (u['displayName'] as String?)
              : displayName;
          email = (email == null || email.isEmpty)
              ? (u['email'] as String?)
              : email;
        }
      }
    } catch (_) {}

    // First, upsert members/{uid} (allowed by rules for the user)
    try {
      final docRef = _membersCol.doc(uid);
      final snap = await docRef.get();
      final joinedAtValue = snap.exists
          ? (snap.data()?['joinedAt'] ?? FieldValue.serverTimestamp())
          : FieldValue.serverTimestamp();
      await docRef.set({
        'uid': uid,
        if (displayName != null && displayName.isNotEmpty)
          'displayName': displayName,
        if (email != null && email.isNotEmpty) 'email': email,
        'joinedAt': joinedAtValue,
        'lastAccessAt': FieldValue.serverTimestamp(),
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    } catch (_) {
      // Non-fatal; if this fails due to rules, UI will still try read-only.
    }

    // Then, best-effort: create meta config (now likely allowed because membership exists)
    try {
      final metaSnap = await _metaDoc.get();
      if (!metaSnap.exists) {
        await _metaDoc.set({
          'limits': {'Expenses': 0.0},
          'goals': {'Savings': 0.0},
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      }
    } catch (_) {
      // Best-effort: ignore if rules or network temporarily block; UI can set later
    }
  }

  // Explicitly provision a new personal account for this uid (used for “Create” flow)
  // Returns true if a new account was created, false if it already existed (no-op).
  Future<bool> createPersonalAccount({String? email}) async {
    var created = false;
    await _db.runTransaction((tx) async {
      final snap = await tx.get(_accountDoc);
      if (snap.exists) return; // already exists
      created = true;
      tx.set(_accountDoc, {
        'createdAt': FieldValue.serverTimestamp(),
        'createdBy': uid,
        if (email != null) 'createdByEmail': email,
        if (email != null) 'createdByEmailLower': email.toLowerCase(),
        'members': [uid],
        'isJoint': false,
      });
    });
    if (created) {
      try {
        await _metaDoc.set({
          'limits': {'Expenses': 0.0},
          'goals': {'Savings': 0.0},
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      } catch (_) {}
      try {
        await _membersCol.doc(uid).set({
          'uid': uid,
          'email': email,
          'joinedAt': FieldValue.serverTimestamp(),
          'lastAccessAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      } catch (_) {}
    }
    return created;
  }

  // Owner: list join requests for this account
  Stream<List<Map<String, dynamic>>> joinRequestsStream() {
    return _joinRequestsCol
        .orderBy('createdAt', descending: true)
        .snapshots()
        .map((qs) => qs.docs.map((d) => ({...d.data(), 'id': d.id})).toList());
  }

  // Owner: approve/deny a join request
  Future<void> setJoinRequestStatus(String requestUid, String status) async {
    final ref = _joinRequestsCol.doc(requestUid);
    if (status == 'denied') {
      // Audit: log denial before delete
      try {
        await _joinRequestsAuditCol.add({
          'action': 'denied',
          'requestUid': requestUid,
          'actedBy': uid,
          'at': FieldValue.serverTimestamp(),
        });
      } catch (_) {}
      // Delete the request so the requester can send a fresh one later
      // (avoids rules that may block requesters from updating after a denial)
      try {
        await ref.delete();
      } on FirebaseException catch (_) {
        // Fallback: mark as denied if delete is blocked, but still attempt to allow re-request
        await ref.set({
          'status': 'denied',
          'lastUpdatedAt': FieldValue.serverTimestamp(),
          'actedBy': uid,
        }, SetOptions(merge: true));
      }
    } else {
      await ref.set({
        'status': status,
        'lastUpdatedAt': FieldValue.serverTimestamp(),
        'actedBy': uid,
      }, SetOptions(merge: true));
      // Audit: log generic status set
      try {
        await _joinRequestsAuditCol.add({
          'action': status,
          'requestUid': requestUid,
          'actedBy': uid,
          'at': FieldValue.serverTimestamp(),
        });
      } catch (_) {}
    }
  }

  // Fallback (no Cloud Functions): owner approves and directly adds member.
  // This updates joinRequests status to 'approved', appends the uid to
  // accounts/{id}.members, and upserts accounts/{id}/members/{uid}.
  Future<void> approveAndAddMember(String requestUid) async {
    await _db.runTransaction((tx) async {
      // Ensure account exists (owner-only UI should guard, but double-check).
      final accountSnap = await tx.get(_accountDoc);
      if (!accountSnap.exists) {
        throw StateError('Account not found.');
      }

      // Read the request for displayName/email to store in member profile.
      final reqRef = _joinRequestsCol.doc(requestUid);
      final reqSnap = await tx.get(reqRef);
      final reqData = reqSnap.data();
      final displayName = reqData?['displayName'];
      final email = reqData?['email'];

      // 1) Mark request approved
      tx.set(reqRef, {
        'status': 'approved',
        'actedBy': uid,
        'lastUpdatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));

      // 2) Add to account members (idempotent)
      tx.update(_accountDoc, {
        'members': FieldValue.arrayUnion([requestUid]),
        'updatedAt': FieldValue.serverTimestamp(),
      });

      // 3) Upsert member profile subdoc
      final memberRef = _membersCol.doc(requestUid);
      tx.set(memberRef, {
        'uid': requestUid,
        if (displayName != null) 'displayName': displayName,
        if (email != null) 'email': email,
        'joinedAt': FieldValue.serverTimestamp(),
        'lastAccessAt': FieldValue.serverTimestamp(),
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    });

    // Audit: log approval
    try {
      await _joinRequestsAuditCol.add({
        'action': 'approved',
        'requestUid': requestUid,
        'actedBy': uid,
        'at': FieldValue.serverTimestamp(),
      });
    } catch (_) {}
  }

  // Owner-only: backfill members subdocs with email/displayName from users/{uid}
  // This helps owners identify members by Gmail without leaving the account.
  Future<void> backfillAllMemberProfilesAsOwner({int limit = 50}) async {
    try {
      final accSnap = await _accountDoc.get();
      if (!accSnap.exists) return;
      final acc = accSnap.data() ?? <String, dynamic>{};
      final isOwner = (acc['createdBy'] as String?) == uid;
      if (!isOwner) {
        return; // Only the owner may write other members' profiles (per rules)
      }

      final members = List<String>.from(acc['members'] ?? const <String>[]);
      if (members.isEmpty) return;

      // Prepare a quick lookup for existing profiles
      final existing = await _membersCol.limit(limit).get();
      final existingMap = {for (final d in existing.docs) d.id: d.data()};

      for (final m in members) {
        try {
          final data = existingMap[m] ?? const <String, dynamic>{};
          final hasEmail =
              (data['email'] is String) &&
              (data['email'] as String).trim().isNotEmpty;
          final hasName =
              (data['displayName'] is String) &&
              (data['displayName'] as String).trim().isNotEmpty;
          if (hasEmail && hasName) continue;

          final uSnap = await _db.collection('users').doc(m).get();
          if (!uSnap.exists) continue;
          final u = uSnap.data() ?? const <String, dynamic>{};
          final update = <String, dynamic>{
            'uid': m,
            'updatedAt': FieldValue.serverTimestamp(),
          };
          if (!hasEmail &&
              (u['email'] is String) &&
              (u['email'] as String).trim().isNotEmpty) {
            update['email'] = (u['email'] as String).trim();
          }
          if (!hasName &&
              (u['displayName'] is String) &&
              (u['displayName'] as String).trim().isNotEmpty) {
            update['displayName'] = (u['displayName'] as String).trim();
          }
          if (update.length > 2) {
            await _membersCol.doc(m).set(update, SetOptions(merge: true));
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  // Adopt ownership when the stored createdByEmail matches the caller's email.
  // Sets createdBy = uid and ensures the caller is in members.
  Future<void> adoptOwnershipIfEmailMatches(String? callerEmail) async {
    if (callerEmail == null || callerEmail.trim().isEmpty) {
      throw StateError('Your account has no email.');
    }
    final callerEmailLower = callerEmail.trim().toLowerCase();
    await _db.runTransaction((tx) async {
      final snap = await tx.get(_accountDoc);
      if (!snap.exists) {
        throw StateError('Account not found.');
      }
      final data = snap.data() ?? <String, dynamic>{};
      final createdBy = (data['createdBy'] as String?) ?? '';
      final createdByEmail = ((data['createdByEmail'] as String?) ?? '')
          .toLowerCase();
      // If already owner, nothing to do
      if (createdBy == uid) return;
      if (createdByEmail.isEmpty || createdByEmail != callerEmailLower) {
        throw StateError('This account was not created with your Gmail.');
      }
      final members = List<String>.from(data['members'] ?? const <String>[]);
      if (!members.contains(uid)) members.add(uid);
      tx.update(_accountDoc, {
        'createdBy': uid,
        'members': members,
        'updatedAt': FieldValue.serverTimestamp(),
        'adoptedBy': uid,
        'adoptedAt': FieldValue.serverTimestamp(),
      });
    });
  }

  // Requester: check own request status
  Future<String?> myJoinRequestStatus() async {
    final doc = await _joinRequestsCol.doc(uid).get();
    if (!doc.exists) return null;
    return (doc.data()?['status'] as String?) ?? 'pending';
  }

  // Streams for real-time sync
  Stream<List<Map<String, dynamic>>> expensesStream() {
    return _expensesCol
        .orderBy('date', descending: true)
        .snapshots()
        .map((qs) => qs.docs.map((d) => _fromDoc(d)).toList());
  }

  Stream<List<Map<String, dynamic>>> savingsStream() {
    return _savingsCol
        .orderBy('date', descending: true)
        .snapshots()
        .map((qs) => qs.docs.map((d) => _fromDoc(d)).toList());
  }

  Stream<List<Map<String, dynamic>>> orStream() {
    return _orCol
        .orderBy('date', descending: true)
        .snapshots()
        .map((qs) => qs.docs.map((d) => _fromDoc(d)).toList());
  }

  Stream<List<Map<String, dynamic>>> billsStream() {
    return _billsCol
        .orderBy('dueDate', descending: true)
        .snapshots()
        .map((qs) => qs.docs.map((d) => _fromBillDoc(d)).toList());
  }

  // Custom Tabs
  Stream<List<Map<String, dynamic>>> customTabsStream() {
    return _customTabsCol
        .orderBy('order', descending: false)
        .snapshots()
        .map(
          (qs) => qs.docs
              .where((d) => (d.data()['archived'] != true))
              .map((d) => _fromCustomTabDoc(d))
              .toList(),
        );
  }

  Future<String> addCustomTab({
    required String title,
    int? order,
    String? withId,
  }) async {
    final data = _toCustomTabDoc({'title': title, 'order': order ?? 0});
    // Enforce maximum number of custom tabs (10) using a counters doc inside meta
    final countersDoc = _accountDoc.collection('meta').doc('counters');
    return FirebaseFirestore.instance.runTransaction((tx) async {
      final countersSnap = await tx.get(countersDoc);
      int current = 0;
      if (countersSnap.exists) {
        final cd = countersSnap.data() as Map<String, dynamic>;
        current = (cd['customTabsCount'] as num?)?.toInt() ?? 0;
      }
      if (withId == null || withId.isEmpty) {
        if (current >= 10) {
          throw Exception('Maximum custom tabs reached (10)');
        }
      }
      // If creating a new tab
      String newId = withId ?? '';
      if (withId != null && withId.isNotEmpty) {
        tx.set(_customTabsCol.doc(withId), data, SetOptions(merge: true));
        newId = withId;
      } else {
        final newRef = _customTabsCol.doc();
        tx.set(newRef, data);
        newId = newRef.id;
        tx.set(countersDoc, {
          'customTabsCount': current + 1,
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      }
      return newId;
    });
  }

  Future<void> renameCustomTab(String id, String title) async {
    await _customTabsCol.doc(id).set({
      'title': title,
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }

  Future<void> setCustomTabOrder(String id, int order) async {
    await _customTabsCol.doc(id).set({
      'order': order,
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }

  Future<void> deleteCustomTab(String id) async {
    final tabRef = _customTabsCol.doc(id);
    final countersDoc = _accountDoc.collection('meta').doc('counters');
    // Delete records in small pages (ignore individual permission failures but track)
    bool hadPermissionErrors = false;
    while (true) {
      final page = await tabRef.collection('records').limit(200).get();
      if (page.docs.isEmpty) break;
      final batch = FirebaseFirestore.instance.batch();
      int added = 0;
      for (final d in page.docs) {
        try {
          batch.delete(d.reference);
          added++;
        } catch (_) {
          hadPermissionErrors = true; // skip this doc
        }
      }
      if (added == 0) break; // nothing we could delete
      try {
        await batch.commit();
      } catch (e) {
        // If batch fails completely, break to avoid infinite loop
        hadPermissionErrors = true;
        break;
      }
    }
    // Delete the tab itself (even if some records remained)
    try {
      await tabRef.delete();
    } catch (e) {
      // Re-throw if it's not a permission issue
      rethrow;
    }
    // Decrement counter (best effort)
    try {
      final snap = await countersDoc.get();
      int current = 0;
      if (snap.exists) {
        final data = snap.data() as Map<String, dynamic>;
        current = (data['customTabsCount'] as num?)?.toInt() ?? 0;
      }
      if (current > 0) {
        await countersDoc.set({
          'customTabsCount': current - 1,
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      }
    } catch (_) {
      // ignore silent counter failure
    }
    if (hadPermissionErrors) {
      throw Exception(
        'Some records could not be removed (permissions) but tab deleted',
      );
    }
  }

  // (additional helper methods)
  CollectionReference<Map<String, dynamic>> _customTabRecordsCol(
    String tabId,
  ) => _customTabsCol.doc(tabId).collection('records');

  Stream<List<Map<String, dynamic>>> customTabRecordsStream(String tabId) {
    return _customTabRecordsCol(tabId)
        .orderBy('date', descending: true)
        .snapshots()
        .map((qs) => qs.docs.map((d) => _fromCustomRecordDoc(d)).toList());
  }

  Future<List<Map<String, dynamic>>> fetchAllCustomTabsOnce() async {
    final qs = await _customTabsCol.orderBy('order', descending: false).get();
    return qs.docs.map((d) => _fromCustomTabDoc(d)).toList();
  }

  Future<List<Map<String, dynamic>>> fetchAllCustomTabRecordsOnce(
    String tabId,
  ) async {
    final qs = await _customTabRecordsCol(
      tabId,
    ).orderBy('date', descending: true).get();
    return qs.docs.map((d) => _fromCustomRecordDoc(d)).toList();
  }

  Future<String> addCustomTabRecord(
    String tabId,
    Map<String, dynamic> item, {
    String? withId,
  }) async {
    final data = _toCustomRecordDoc(item);
    if (withId != null && withId.isNotEmpty) {
      await _customTabRecordsCol(
        tabId,
      ).doc(withId).set(data, SetOptions(merge: true));
      return withId;
    }
    final ref = await _customTabRecordsCol(tabId).add(data);
    return ref.id;
  }

  Future<void> updateCustomTabRecord(
    String tabId,
    String id,
    Map<String, dynamic> item,
  ) async {
    // Support receipt removal/ replacement.
    final docRef = _customTabRecordsCol(tabId).doc(id);
    String? oldReceiptUid;
    List<String> oldReceiptUids = const <String>[];
    try {
      final existing = await docRef.get();
      if (existing.exists) {
        final data = existing.data();
        if (data != null) {
          oldReceiptUid = data['receiptUid']?.toString();
          if (data['receiptUids'] is List) {
            oldReceiptUids = (data['receiptUids'] as List)
                .whereType<String>()
                .toList();
          }
        }
      }
    } catch (_) {}

    final bool hasIncomingSingle =
        item['ReceiptUid'] is String &&
        (item['ReceiptUid'] as String).isNotEmpty;
    final bool hasIncomingMulti =
        item['ReceiptUids'] is List && (item['ReceiptUids'] as List).isNotEmpty;
    final bool receiptRemoved =
        item['ReceiptRemoved'] == true &&
        !hasIncomingSingle &&
        !hasIncomingMulti;
    final hasNewReceipt =
        item['ReceiptUid'] != null &&
        (item['ReceiptUid'] as String).isNotEmpty &&
        item['ReceiptUid'] != oldReceiptUid;

    final updateData = _toCustomRecordDoc(item);
    // If explicitly removed receipts, clear both single and multi and delete local files
    if (receiptRemoved) {
      if (oldReceiptUid != null && oldReceiptUid.isNotEmpty) {
        try {
          await LocalReceiptService().deleteReceipt(
            accountId: accountId,
            collection: 'custom_$tabId',
            docId: oldReceiptUid,
            receiptUid: oldReceiptUid,
          );
        } catch (_) {}
      }
      if (oldReceiptUids.isNotEmpty) {
        for (final uid in oldReceiptUids) {
          try {
            await LocalReceiptService().deleteReceipt(
              accountId: accountId,
              collection: 'custom_$tabId',
              docId: uid,
              receiptUid: uid,
            );
          } catch (_) {}
        }
      }
      updateData['receiptUid'] = FieldValue.delete();
      updateData['receiptUrl'] = FieldValue.delete();
      updateData['receiptUids'] = FieldValue.delete();
      updateData['receiptUrls'] = FieldValue.delete();
    }

    // If new receipt different from old, optionally cleanup old local file
    if (hasNewReceipt &&
        oldReceiptUid != null &&
        oldReceiptUid.isNotEmpty &&
        oldReceiptUid != item['ReceiptUid']) {
      try {
        await LocalReceiptService().deleteReceipt(
          accountId: accountId,
          collection: 'custom_$tabId',
          docId: oldReceiptUid,
          receiptUid: oldReceiptUid,
        );
      } catch (_) {}
    }

    await docRef.set(updateData, SetOptions(merge: true));
  }

  Future<void> deleteCustomTabRecord(String tabId, String id) async {
    final docRef = _customTabRecordsCol(tabId).doc(id);
    String? receiptUid;
    try {
      final snap = await docRef.get();
      if (snap.exists) {
        final data = snap.data();
        if (data != null) receiptUid = data['receiptUid']?.toString();
      }
    } catch (_) {}
    try {
      if (receiptUid != null && receiptUid.isNotEmpty) {
        await LocalReceiptService().deleteReceipt(
          accountId: accountId,
          collection: 'custom_$tabId',
          docId: receiptUid,
          receiptUid: receiptUid,
        );
      }
    } catch (_) {}
    await docRef.delete();
  }

  // (Removed duplicate deleteCustomTab; transactional version earlier handles counter decrement & record deletion)

  // One-shot fetchers for backup/restore flows
  Future<List<Map<String, dynamic>>> fetchAllExpensesOnce() async {
    final qs = await _expensesCol.orderBy('date', descending: true).get();
    return qs.docs.map((d) => _fromDoc(d)).toList();
  }

  Future<List<Map<String, dynamic>>> fetchAllSavingsOnce() async {
    final qs = await _savingsCol.orderBy('date', descending: true).get();
    return qs.docs.map((d) => _fromDoc(d)).toList();
  }

  Future<List<Map<String, dynamic>>> fetchAllOrOnce() async {
    final qs = await _orCol.orderBy('date', descending: true).get();
    return qs.docs.map((d) => _fromDoc(d)).toList();
  }

  // Find Firestore doc id by a stored receiptUid (if present on row)
  Future<String?> findDocIdByReceiptUid({
    required String collection, // 'expenses' | 'savings'
    required String receiptUid,
  }) async {
    final col = switch (collection) {
      'expenses' => _expensesCol,
      'savings' => _savingsCol,
      'or' => _orCol,
      _ => _savingsCol, // fallback
    };
    final qs = await col
        .where('receiptUid', isEqualTo: receiptUid)
        .limit(1)
        .get();
    if (qs.docs.isEmpty) return null;
    return qs.docs.first.id;
  }

  Stream<Map<String, dynamic>> metaStream() {
    return _metaDoc.snapshots().map((d) => d.data() ?? {});
  }

  // Mutations
  Future<String> addExpense(Map<String, dynamic> item, {String? withId}) async {
    if (withId != null && withId.isNotEmpty) {
      await _expensesCol.doc(withId).set(_toDoc(item));
      return withId;
    }
    final ref = await _expensesCol.add(_toDoc(item));
    return ref.id;
  }

  Future<void> updateExpense(String id, Map<String, dynamic> item) async {
    await _expensesCol.doc(id).set(_toDoc(item), SetOptions(merge: true));
  }

  Future<void> deleteExpense(String id) async {
    await _expensesCol.doc(id).delete();
  }

  Future<String> addSaving(Map<String, dynamic> item, {String? withId}) async {
    if (withId != null && withId.isNotEmpty) {
      await _savingsCol.doc(withId).set(_toDoc(item));
      return withId;
    }
    final ref = await _savingsCol.add(_toDoc(item));
    return ref.id;
  }

  Future<String> addOr(Map<String, dynamic> item, {String? withId}) async {
    if (withId != null && withId.isNotEmpty) {
      await _orCol.doc(withId).set(_toDoc(item));
      return withId;
    }
    final ref = await _orCol.add(_toDoc(item));
    return ref.id;
  }

  Future<void> updateSaving(String id, Map<String, dynamic> item) async {
    await _savingsCol.doc(id).set(_toDoc(item), SetOptions(merge: true));
  }

  Future<void> updateOr(String id, Map<String, dynamic> item) async {
    await _orCol.doc(id).set(_toDoc(item), SetOptions(merge: true));
  }

  Future<void> deleteSaving(String id) async {
    await _savingsCol.doc(id).delete();
  }

  Future<void> deleteOr(String id) async {
    await _orCol.doc(id).delete();
  }

  Future<String> addBill(Map<String, dynamic> item, {String? withId}) async {
    if (withId != null && withId.isNotEmpty) {
      await _billsCol.doc(withId).set(_toBillDoc(item));
      return withId;
    }
    final ref = await _billsCol.add(_toBillDoc(item));
    return ref.id;
  }

  Future<void> updateBill(String id, Map<String, dynamic> item) async {
    await _billsCol.doc(id).set(_toBillDoc(item), SetOptions(merge: true));
  }

  Future<void> deleteBill(String id) async {
    await _billsCol.doc(id).delete();
  }

  Future<void> setExpenseLimit(double amount) async {
    await _metaDoc.set({
      'limits': {'Expenses': amount},
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }

  Future<void> setSavingsGoal(double amount) async {
    await _metaDoc.set({
      'goals': {'Savings': amount},
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }

  Future<void> setExpensesLimitPercents(Map<String, double> percents) async {
    await _metaDoc.set({
      'expensesLimitPercent': percents,
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }

  Future<void> setSavingsGoalPercents(Map<String, double> percents) async {
    await _metaDoc.set({
      'savingsGoalPercent': percents,
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }

  /// Rename a category across all records in a collection.
  /// kind: 'expenses' or 'savings'
  /// Returns number of documents updated.
  Future<int> renameCategory({
    required String kind,
    required String oldName,
    required String newName,
  }) async {
    final col = switch (kind) {
      'expenses' => _expensesCol,
      'savings' => _savingsCol,
      _ => throw ArgumentError('Unsupported kind: $kind'),
    };
    // Fetch all docs with the old category name
    final qs = await col.where('category', isEqualTo: oldName).get();
    final docs = qs.docs;
    int updated = 0;
    const int chunk = 400; // stay below 500 batch limit
    for (int i = 0; i < docs.length; i += chunk) {
      final end = (i + chunk < docs.length) ? (i + chunk) : docs.length;
      final batch = _db.batch();
      for (int j = i; j < end; j++) {
        final ref = col.doc(docs[j].id);
        batch.set(ref, {
          'category': newName,
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
        updated++;
      }
      await batch.commit();
    }
    return updated;
  }

  /// Rename a subcategory across all records in a collection, limited to a specific category.
  /// kind: 'expenses' or 'savings'
  Future<int> renameSubcategory({
    required String kind,
    required String category,
    required String oldName,
    required String newName,
  }) async {
    final col = switch (kind) {
      'expenses' => _expensesCol,
      'savings' => _savingsCol,
      _ => throw ArgumentError('Unsupported kind: $kind'),
    };
    // Fetch docs that match both category and subcategory
    final qs = await col
        .where('category', isEqualTo: category)
        .where('subcategory', isEqualTo: oldName)
        .get();
    final docs = qs.docs;
    int updated = 0;
    const int chunk = 400; // batch write safety
    for (int i = 0; i < docs.length; i += chunk) {
      final end = (i + chunk < docs.length) ? (i + chunk) : docs.length;
      final batch = _db.batch();
      for (int j = i; j < end; j++) {
        final ref = col.doc(docs[j].id);
        batch.set(ref, {
          'subcategory': newName,
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
        updated++;
      }
      await batch.commit();
    }
    return updated;
  }

  /// Count number of records using a category.
  Future<int> countCategoryUsage({
    required String kind,
    required String name,
  }) async {
    final col = switch (kind) {
      'expenses' => _expensesCol,
      'savings' => _savingsCol,
      _ => throw ArgumentError('Unsupported kind: $kind'),
    };
    final qs = await col.where('category', isEqualTo: name).limit(1).get();
    if (qs.docs.isEmpty) return 0;
    // We only need to know if it's used at all; do a light count
    // For more accurate count, remove limit and return length (may be heavy)
    return qs.docs.length;
  }

  /// Count number of records using a subcategory under a specific category.
  Future<int> countSubcategoryUsage({
    required String kind,
    required String category,
    required String name,
  }) async {
    final col = switch (kind) {
      'expenses' => _expensesCol,
      'savings' => _savingsCol,
      _ => throw ArgumentError('Unsupported kind: $kind'),
    };
    final qs = await col
        .where('category', isEqualTo: category)
        .where('subcategory', isEqualTo: name)
        .limit(1)
        .get();
    if (qs.docs.isEmpty) return 0;
    return qs.docs.length;
  }

  Map<String, dynamic> _fromDoc(DocumentSnapshot<Map<String, dynamic>> d) {
    final data = d.data() ?? {};
    return {
      'id': d.id,
      'Category': data['category'],
      'Subcategory': data['subcategory'],
      'Amount': (data['amount'] as num?)?.toDouble() ?? 0.0,
      'Date': (data['date'] is Timestamp)
          ? (data['date'] as Timestamp).toDate().toIso8601String()
          : (data['date']?.toString() ?? ''),
      'ValidUntil': (data['validUntil'] is Timestamp)
          ? (data['validUntil'] as Timestamp).toDate().toIso8601String()
          : (data['validUntil']?.toString() ?? ''),
      'Note': data['note'],
      // Receipts are large; store as URL in cloud storage ideally.
      // Single URL (legacy) and plural URLs (new)
      'ReceiptUrl': data['receiptUrl'],
      'ReceiptUrls': (data['receiptUrls'] is List)
          ? (data['receiptUrls'] as List).whereType<String>().toList()
          : null,
      // Stable identifier(s) for attached receipt image(s)
      'ReceiptUid': data['receiptUid'],
      'ReceiptUids': (data['receiptUids'] is List)
          ? (data['receiptUids'] as List).whereType<String>().toList()
          : null,
      'CreatedBy': data['createdBy'],
    };
  }

  Map<String, dynamic> _fromBillDoc(DocumentSnapshot<Map<String, dynamic>> d) {
    final data = d.data() ?? {};
    String dueDateStr = '';
    final rawDue = data['dueDate'];
    if (rawDue is Timestamp) {
      final dt = rawDue.toDate();
      dueDateStr =
          '${dt.year.toString().padLeft(4, '0')}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
    } else if (rawDue != null) {
      // Accept ISO 8601 or yyyy-MM-dd stored as string
      final dt = DateTime.tryParse(rawDue.toString());
      if (dt != null) {
        dueDateStr =
            '${dt.year.toString().padLeft(4, '0')}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
      } else {
        dueDateStr = rawDue.toString();
      }
    }
    return {
      'id': d.id,
      'Name': data['name'] ?? 'Bill',
      'Amount': (data['amount'] as num?)?.toDouble() ?? 0.0,
      'Due Date': dueDateStr,
      'Time': data['time']?.toString() ?? '',
      'Repeat': data['repeat']?.toString() ?? 'None',
      'Enabled': (data['enabled'] as bool?) ?? true,
      'Note': data['note']?.toString() ?? '',
      // New: persist reminders-per-day and default to 1 when missing
      'RemindersPerDay': ((data['remindersPerDay'] as num?)?.toInt() ?? 1)
          .clamp(0, 1),
      'CreatedBy': data['createdBy'],
    };
  }

  Map<String, dynamic> _toDoc(Map<String, dynamic> item) {
    return {
      'category': item['Category'],
      'subcategory': item['Subcategory'],
      'amount': (item['Amount'] as num?)?.toDouble() ?? 0.0,
      'date': _parseDate(item['Date']),
      if (item['ValidUntil'] != null &&
          item['ValidUntil'].toString().isNotEmpty)
        'validUntil': _parseDate(item['ValidUntil']),
      'note': item['Note'],
      // Prefer plural fields when present (backwards-compatible)
      if ((item['ReceiptUrls'] ?? item['receiptUrls']) != null)
        'receiptUrls': item['ReceiptUrls'] ?? item['receiptUrls'],
      if ((item['ReceiptUids'] ?? item['receiptUids']) != null)
        'receiptUids': item['ReceiptUids'] ?? item['receiptUids'],
      // Keep legacy single value for compatibility
      if ((item['ReceiptUrl'] ?? item['receiptUrl']) != null)
        'receiptUrl':
            item['ReceiptUrl'] ??
            item['receiptUrl'], // files should be uploaded separately
      if ((item['ReceiptUid'] ?? item['receiptUid']) != null)
        'receiptUid': item['ReceiptUid'] ?? item['receiptUid'],
      'createdBy': uid,
      'updatedAt': FieldValue.serverTimestamp(),
    };
  }

  Map<String, dynamic> _toBillDoc(Map<String, dynamic> item) {
    return {
      'name': item['Name'],
      'amount': (item['Amount'] as num?)?.toDouble() ?? 0.0,
      'dueDate': _parseDate(item['Due Date']),
      'time': item['Time'], // 'HH:mm'
      'repeat': item['Repeat'] ?? 'None',
      'enabled': item['Enabled'] ?? true,
      'note': item['Note'],
      // New: store reminders-per-day as an integer field (0..1). Default 1.
      'remindersPerDay': ((item['RemindersPerDay'] as num?)?.toInt() ?? 1)
          .clamp(0, 1),
      'createdBy': uid,
      'updatedAt': FieldValue.serverTimestamp(),
    };
  }

  Map<String, dynamic> _fromCustomTabDoc(
    DocumentSnapshot<Map<String, dynamic>> d,
  ) {
    final data = d.data() ?? {};
    return {
      'id': d.id,
      'title': data['title']?.toString() ?? 'Tab',
      'order': (data['order'] as num?)?.toInt() ?? 0,
      'createdBy': data['createdBy'],
      'categories': (data['categories'] is List)
          ? (data['categories'] as List).whereType<String>().toList()
          : <String>[],
    };
  }

  Map<String, dynamic> _toCustomTabDoc(Map<String, dynamic> item) {
    return {
      'title': item['title']?.toString() ?? 'Tab',
      'order': (item['order'] as num?)?.toInt() ?? 0,
      'createdBy': uid,
      'createdAt': FieldValue.serverTimestamp(),
      'updatedAt': FieldValue.serverTimestamp(),
      if (item['categories'] is List) 'categories': item['categories'],
    };
  }

  Future<void> updateCustomTabCategories(
    String tabId,
    List<String> categories,
  ) async {
    await _customTabsCol.doc(tabId).set({
      'categories': categories.take(50).toList(),
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }

  Map<String, dynamic> _fromCustomRecordDoc(
    DocumentSnapshot<Map<String, dynamic>> d,
  ) {
    final data = d.data() ?? {};
    return {
      'id': d.id,
      'Title': data['title']?.toString() ?? 'Untitled',
      'Category':
          data['category']?.toString() ??
          data['title']?.toString() ??
          'Untitled',
      'Amount': (data['amount'] as num?)?.toDouble() ?? 0.0,
      'Date': (data['date'] is Timestamp)
          ? (data['date'] as Timestamp).toDate().toIso8601String()
          : (data['date']?.toString() ?? ''),
      'Note': data['note']?.toString() ?? '',
      'CreatedBy': data['createdBy'],
      'ReceiptUid': data['receiptUid'],
      'ReceiptUids': (data['receiptUids'] is List)
          ? (data['receiptUids'] as List).whereType<String>().toList()
          : null,
      'ReceiptUrl': data['receiptUrl'],
      // Correctly map plural receipt URLs (was using a mis-cased key)
      'ReceiptUrls': (data['receiptUrls'] is List)
          ? (data['receiptUrls'] as List).whereType<String>().toList()
          : null,
    };
  }

  Map<String, dynamic> _toCustomRecordDoc(Map<String, dynamic> item) {
    return {
      'title': item['Title'] ?? item['title'] ?? 'Untitled',
      'category':
          item['Category'] ??
          item['category'] ??
          item['Title'] ??
          item['title'] ??
          'Untitled',
      'amount':
          (item['Amount'] as num?)?.toDouble() ??
          (double.tryParse(item['amount']?.toString() ?? '') ?? 0.0),
      'date': _parseDate(item['Date']),
      'note': item['Note'] ?? item['note'],
      'createdBy': uid,
      'updatedAt': FieldValue.serverTimestamp(),
      'createdAt': FieldValue.serverTimestamp(),
      if ((item['ReceiptUids'] ?? item['receiptUids']) != null)
        'receiptUids': item['ReceiptUids'] ?? item['receiptUids'],
      if ((item['ReceiptUrls'] ?? item['receiptUrls']) != null)
        'receiptUrls': item['ReceiptUrls'] ?? item['receiptUrls'],
      // backward compat single values
      if ((item['ReceiptUid'] ?? item['receiptUid']) != null)
        'receiptUid': item['ReceiptUid'] ?? item['receiptUid'],
      if ((item['ReceiptUrl'] ?? item['receiptUrl']) != null)
        'receiptUrl': item['ReceiptUrl'] ?? item['receiptUrl'],
    };
  }

  Timestamp? _parseDate(Object? raw) {
    if (raw == null) return null;
    if (raw is DateTime) return Timestamp.fromDate(raw);
    final dt = DateTime.tryParse(raw.toString());
    return dt != null ? Timestamp.fromDate(dt) : null;
  }
}
