// Clean single-definition main.dart to resolve duplicate classes
import 'dart:async';
import 'dart:math';
import 'dart:ui' show ImageFilter;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:share_plus/share_plus.dart';
import 'package:firebase_messaging/firebase_messaging.dart';

import 'main_tabs_page.dart';
import 'widgets/app_gradient_background.dart';
import 'services/auth_service.dart';
import 'services/firebase_service.dart';
import 'services/shared_account_repository.dart';
import 'services/notification_service.dart';
import 'features/bills/bills_tab.dart';
import 'services/push_messaging_service.dart';
import 'services/inbox_service.dart';
import 'services/join_request_watcher.dart';
import 'services/user_prefs_service.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await FirebaseService.init();
  // Ensure Hive is initialized and the box is opened before any Hive.box() usage.
  await Hive.initFlutter();
  await Hive.openBox('budgetBox');
  // Prepare local notifications (channels, permissions)
  await NotificationService().init();
  // Refill any persisted future plans (schedule upcoming window) after notification init
  try {
    await refillScheduledFromPersistedPlans();
  } catch (e) {
    // ignore: avoid_print
    if (kDebugMode) print('[ReschedDebug][ERROR] refill on launch failed: $e');
  }
  // Register background handler for FCM (must be a top-level or static function)
  FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);
  runApp(const MyApp());
}

class MyApp extends StatefulWidget {
  const MyApp({super.key});
  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> with WidgetsBindingObserver {
  final GlobalKey<NavigatorState> _navKey = GlobalKey<NavigatorState>();
  bool isSignedIn = FirebaseAuth.instance.currentUser != null;
  String? accountId;
  List<String> linkedAccounts = const [];
  String? _lastUid;
  late final Stream<User?> _authSub;

  // Exposed as a VoidCallback; runs async work in the background.
  void _afterSignIn() {
    () async {
      await _afterSignInImpl();
    }();
  }

  Future<void> _afterSignInImpl() async {
    final box = await Hive.openBox('budgetBox');
    final user = FirebaseAuth.instance.currentUser;
    final uid = user?.uid;
    if (uid == null) return; // defensive
    final email = (user?.email ?? '').toString();
    final emailLowerForCompare = email.toLowerCase();
    final displayName = (user?.displayName ?? '').toString();
    final photoURL = (user?.photoURL ?? '').toString();
    debugPrint('BB sign-in: uid=$uid email=$email');
    final linkedKey = 'linkedAccounts_$uid';
    final activeKey = 'accountId_$uid';
    final hiddenKey = 'hiddenAccounts_$uid';
    final userDocIdKey = 'userDocId_$uid';
    String? active = box.get(activeKey) as String?;
    // Treat empty string as null so selection logic can run
    if (active != null && active.trim().isEmpty) {
      active = null;
    }
    // Early validation: if a previous active exists but is no longer accessible or doesn't exist, clear it
    if (active != null) {
      try {
        final snap = await FirebaseFirestore.instance
            .collection('accounts')
            .doc(active)
            .get();
        bool keep = false;
        if (snap.exists) {
          final data = snap.data();
          final createdBy =
              ((data ?? const <String, dynamic>{})['createdBy'] ?? '')
                  .toString();
          final createdByEmail =
              ((data ?? const <String, dynamic>{})['createdByEmail'] ?? '')
                  .toString();
          final members =
              ((data ?? const <String, dynamic>{})['members'] as List?)
                  ?.whereType<dynamic>()
                  .map((e) => e.toString())
                  .toList() ??
              const <String>[];
          keep =
              (createdBy.isNotEmpty && createdBy == uid) ||
              (createdByEmail.isNotEmpty &&
                  createdByEmail.toLowerCase() == emailLowerForCompare) ||
              members.contains(uid);
        }
        if (!keep) {
          await box.delete(activeKey);
          active = null;
          debugPrint('BB init: cleared stale/invalid active');
        }
      } catch (_) {
        // On error, do not trust the stale value
        await box.delete(activeKey);
        active = null;
      }
    }
    List<String> savedAccounts = List<String>.from(box.get(linkedKey) ?? []);
    // Load per-user hidden accounts (local-only removals)
    final hiddenList = box.get(hiddenKey);
    var hidden = <String>{
      if (hiddenList is List) ...hiddenList.whereType<String>(),
    };
    // Merge in cloud-level hidden preferences so reinstalls are respected
    try {
      final cloudHidden = await UserPrefsService.getHiddenAccounts();
      if (cloudHidden.isNotEmpty) {
        hidden = {...hidden, ...cloudHidden};
        await box.put(hiddenKey, hidden.toList());
      }
    } catch (_) {}
    // Per-user stable personal account number key/value
    final personalKey = 'personalAccountNumber_$uid';
    // Early adoption/ensure: respect existing mapping if present to avoid creating duplicates.
    // Behavior:
    // - If userEmails/emailLower exists and points to another userDocId, DO NOT create users/<uid> or overwrite mapping.
    // - If userEmails maps to uid (or doesn't exist), ensure users/<uid> exists/updated and set mapping to uid.
    final emailKeyEarly = email.trim().toLowerCase();
    bool ensuredUserEarly = false;
    String ensuredAccountNumber = '';
    // Try to adopt an existing account as personal to avoid creating a new one.
    String existingPersonalCandidate = '';
    try {
      // Prefer ownership-by-email (legacy), then createdBy==uid
      try {
        final qEmail = await FirebaseFirestore.instance
            .collection('accounts')
            .where('createdByEmail', isEqualTo: email)
            .limit(1)
            .get();
        if (qEmail.docs.isNotEmpty) {
          existingPersonalCandidate = qEmail.docs.first.id;
        }
      } catch (_) {}
      if (existingPersonalCandidate.isEmpty) {
        try {
          final qEmailLower = await FirebaseFirestore.instance
              .collection('accounts')
              .where('createdByEmailLower', isEqualTo: emailLowerForCompare)
              .limit(1)
              .get();
          if (qEmailLower.docs.isNotEmpty) {
            existingPersonalCandidate = qEmailLower.docs.first.id;
          }
        } catch (_) {}
      }
      if (existingPersonalCandidate.isEmpty) {
        try {
          final qUid = await FirebaseFirestore.instance
              .collection('accounts')
              .where('createdBy', isEqualTo: uid)
              .limit(1)
              .get();
          if (qUid.docs.isNotEmpty) {
            existingPersonalCandidate = qUid.docs.first.id;
          }
        } catch (_) {}
      }
      // Fallback: if user is a member of any account, adopt that as personal instead of generating
      if (existingPersonalCandidate.isEmpty) {
        try {
          final qMember = await FirebaseFirestore.instance
              .collection('accounts')
              .where('members', arrayContains: uid)
              .limit(1)
              .get();
          if (qMember.docs.isNotEmpty) {
            existingPersonalCandidate = qMember.docs.first.id;
          }
        } catch (_) {}
      }
    } catch (_) {}

    try {
      await FirebaseFirestore.instance.runTransaction((tx) async {
        final usersCol = FirebaseFirestore.instance.collection('users');
        final userRef = usersCol.doc(uid);
        final mapRef = FirebaseFirestore.instance
            .collection('userEmails')
            .doc(emailKeyEarly);
        final mapSnap = await tx.get(mapRef);

        final mappedId =
            ((mapSnap.data() ?? const <String, dynamic>{})['userDocId'] ?? '')
                .toString();
        if (mapSnap.exists && mappedId.isNotEmpty && mappedId != uid) {
          // Legacy mapping exists to a different document. Respect it; do not create users/<uid> or rewrite mapping.
          ensuredUserEarly = true; // We already have a user record to use.
        } else if (mapSnap.exists && mappedId == uid) {
          // Mapping already points to this uid; ensure users/<uid> exists and is up-to-date.
          final uSnap = await tx.get(userRef);
          if (!uSnap.exists) {
            ensuredAccountNumber = existingPersonalCandidate.isNotEmpty
                ? existingPersonalCandidate
                : '';
            final data = <String, dynamic>{
              'uid': uid,
              'email': email,
              'emailLower': emailKeyEarly,
              if (displayName.isNotEmpty) 'displayName': displayName,
              if (photoURL.isNotEmpty) 'photoURL': photoURL,
              'dateCreated': FieldValue.serverTimestamp(),
              'createdAt': FieldValue.serverTimestamp(),
              'lastLoginAt': FieldValue.serverTimestamp(),
              'updatedAt': FieldValue.serverTimestamp(),
            };
            if (ensuredAccountNumber.isNotEmpty) {
              data['accountNumber'] = ensuredAccountNumber;
            }
            tx.set(userRef, data);
          } else {
            final data = uSnap.data();
            ensuredAccountNumber = ((data?['accountNumber']) ?? '').toString();
            if (ensuredAccountNumber.isEmpty) {
              ensuredAccountNumber = existingPersonalCandidate.isNotEmpty
                  ? existingPersonalCandidate
                  : '';
            }
            final upd = <String, dynamic>{
              'uid': uid,
              'email': email,
              'emailLower': emailKeyEarly,
              if (displayName.isNotEmpty) 'displayName': displayName,
              if (photoURL.isNotEmpty) 'photoURL': photoURL,
              if (ensuredAccountNumber.isNotEmpty)
                'accountNumber': ensuredAccountNumber,
              if ((data?['dateCreated']) == null)
                'dateCreated': FieldValue.serverTimestamp(),
              if ((data?['createdAt']) == null)
                'createdAt': FieldValue.serverTimestamp(),
              'lastLoginAt': FieldValue.serverTimestamp(),
              'updatedAt': FieldValue.serverTimestamp(),
            };
            tx.set(userRef, upd, SetOptions(merge: true));
          }
          // Keep mapping as-is; it already points to uid.
          ensuredUserEarly = true;
        } else {
          // Mapping does not exist; defer to adoption flow to find and reuse a legacy user doc.
          // Do not create users/<uid> or write mapping here to avoid duplicates.
        }
      });
      if (ensuredUserEarly) {
        try {
          // If mapping pointed elsewhere, prefer persisting that id locally for future reference
          final mapping = await FirebaseFirestore.instance
              .collection('userEmails')
              .doc(emailKeyEarly)
              .get();
          final chosenId =
              ((mapping.data() ?? const <String, dynamic>{})['userDocId'] ?? '')
                  .toString();
          if (chosenId.isNotEmpty) await box.put(userDocIdKey, chosenId);
          if (chosenId == uid && ensuredAccountNumber.isNotEmpty) {
            await box.put(personalKey, ensuredAccountNumber);
          }
          debugPrint(
            'BB ensureUser: honored mapping to users/$chosenId (personal=$ensuredAccountNumber)',
          );
        } catch (_) {}
      }
    } catch (e) {
      debugPrint('BB ensureUser: failed to ensure/adopt user early: $e');
    }
    // If we cannot reach/repair the user doc (rules/offline), prefer the
    // personal account first as the active account to avoid confusing state.
    // We always prefer the known personal account as initial active when available.
    String? storedPersonal;
    try {
      final pv = box.get(personalKey);
      storedPersonal = pv is String && pv.isNotEmpty ? pv : null;
    } catch (_) {
      storedPersonal = null;
    }

    // 1) Prefer adopting an existing user doc by email; do not create a new one if one exists
    String accountNumber = '';
    bool wrotePersonalThisSession = false;
    // If we already ensured or honored existing mapping, avoid heavy adoption queries.
    if (ensuredUserEarly && ensuredAccountNumber.isNotEmpty) {
      accountNumber = ensuredAccountNumber;
      try {
        await box.put(personalKey, accountNumber);
        wrotePersonalThisSession = true;
      } catch (_) {}
    }
    try {
      if (ensuredUserEarly && ensuredAccountNumber.isNotEmpty) {
        // We already resolved a personal account; skip heavy adoption.
        throw '_skip_adoption_';
      }
      final usersCol = FirebaseFirestore.instance.collection('users');
      final emailKey = email.trim().toLowerCase();
      final persistedUserDocId = box.get(userDocIdKey) as String?;
      DocumentSnapshot<Map<String, dynamic>>? adopted;
      String? mappedIdFromMapping;
      bool mappingDocExists = false;

      if (persistedUserDocId != null && persistedUserDocId.isNotEmpty) {
        try {
          final snap = await usersCol.doc(persistedUserDocId).get();
          if (snap.exists) adopted = snap;
        } catch (_) {}
      }

      if (adopted == null) {
        try {
          final mappingRef = FirebaseFirestore.instance
              .collection('userEmails')
              .doc(emailKey);
          final m = await mappingRef.get();
          if (m.exists) {
            mappingDocExists = true;
            final data = m.data();
            final mappedId =
                ((data ?? const <String, dynamic>{})['userDocId'] ?? '')
                    as String;
            if (mappedId.isNotEmpty) {
              mappedIdFromMapping = mappedId;
              final snap = await usersCol.doc(mappedId).get();
              if (snap.exists) adopted = snap;
            }
          }
        } catch (_) {}
      }

      List<DocumentSnapshot<Map<String, dynamic>>> candidates = [];
      if (adopted == null) {
        try {
          final byLower = await usersCol
              .where('emailLower', isEqualTo: emailKey)
              .limit(20)
              .get();
          candidates = byLower.docs
              .cast<DocumentSnapshot<Map<String, dynamic>>>();
        } catch (_) {}
      }
      if (candidates.isEmpty) {
        try {
          final exact = await usersCol
              .where('email', isEqualTo: email)
              .limit(20)
              .get();
          candidates = exact.docs
              .cast<DocumentSnapshot<Map<String, dynamic>>>();
          if (candidates.isEmpty && emailKey != email) {
            final lowerOnEmail = await usersCol
                .where('email', isEqualTo: emailKey)
                .limit(20)
                .get();
            candidates = lowerOnEmail.docs
                .cast<DocumentSnapshot<Map<String, dynamic>>>();
          }
        } catch (_) {}
      }
      if (candidates.isEmpty) {
        for (final field in const [
          'mail',
          'emailAddress',
          'userEmail',
          'gmail',
          'username',
        ]) {
          try {
            final q1 = await usersCol
                .where(field, isEqualTo: email)
                .limit(20)
                .get();
            if (q1.docs.isNotEmpty) {
              candidates = q1.docs
                  .cast<DocumentSnapshot<Map<String, dynamic>>>();
              break;
            }
            final q2 = await usersCol
                .where(field, isEqualTo: emailKey)
                .limit(20)
                .get();
            if (q2.docs.isNotEmpty) {
              candidates = q2.docs
                  .cast<DocumentSnapshot<Map<String, dynamic>>>();
              break;
            }
          } catch (_) {}
        }
      }
      if (adopted == null && candidates.isEmpty) {
        try {
          final emailIdSnap = await usersCol.doc(email).get();
          if (emailIdSnap.exists) {
            candidates = [emailIdSnap];
          } else {
            final emailLowerIdSnap = await usersCol.doc(emailKey).get();
            if (emailLowerIdSnap.exists) {
              candidates = [emailLowerIdSnap];
            }
          }
        } catch (_) {}
      }
      if (adopted == null && candidates.isEmpty) {
        try {
          final byUid = await usersCol
              .where('uid', isEqualTo: uid)
              .limit(20)
              .get();
          if (byUid.docs.isNotEmpty) {
            candidates = byUid.docs
                .cast<DocumentSnapshot<Map<String, dynamic>>>();
          }
        } catch (_) {}
      }
      if (adopted != null || candidates.isNotEmpty) {
        DocumentSnapshot<Map<String, dynamic>> chosen;
        if (adopted != null) {
          chosen = adopted;
        } else {
          try {
            chosen = candidates.firstWhere(
              (d) =>
                  (((d.data() ?? const <String, dynamic>{})['accountNumber'] ??
                              '')
                          .toString())
                      .isNotEmpty,
            );
          } catch (_) {
            chosen = candidates.first;
          }
        }
        var data = chosen.data() ?? <String, dynamic>{};
        accountNumber = (data['accountNumber'] ?? '').toString();
        await chosen.reference.set({
          'uid': uid,
          'email': email,
          'emailLower': emailKey,
          if ((data['dateCreated']) == null)
            'dateCreated': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
        if (accountNumber.isEmpty) {
          String genLetters(int n) {
            const letters = 'ABCDEFGHJKLMNPQRSTUVWXYZ';
            final r = Random();
            return String.fromCharCodes(
              List.generate(
                n,
                (_) => letters.codeUnitAt(r.nextInt(letters.length)),
              ),
            );
          }

          String genDigits(int n) {
            const digits = '0123456789';
            final r = Random();
            return String.fromCharCodes(
              List.generate(
                n,
                (_) => digits.codeUnitAt(r.nextInt(digits.length)),
              ),
            );
          }

          accountNumber = 'BB-${genLetters(4)}-${genDigits(4)}';
          await chosen.reference.set({
            'accountNumber': accountNumber,
          }, SetOptions(merge: true));
        }
        await box.put(userDocIdKey, chosen.id);
        try {
          if (accountNumber.isNotEmpty) {
            await box.put(personalKey, accountNumber);
            wrotePersonalThisSession = true;
          }
        } catch (_) {}
        try {
          await FirebaseFirestore.instance
              .collection('userEmails')
              .doc(emailKey)
              .set({
                'userDocId': chosen.id,
                'emailLower': emailKey,
                'email': email,
                'uid': uid,
                'updatedAt': FieldValue.serverTimestamp(),
              }, SetOptions(merge: true));
        } catch (_) {}
      } else {
        String ensureAccountNumber() {
          String genLetters(int n) {
            const letters = 'ABCDEFGHJKLMNPQRSTUVWXYZ';
            final r = Random();
            return String.fromCharCodes(
              List.generate(
                n,
                (_) => letters.codeUnitAt(r.nextInt(letters.length)),
              ),
            );
          }

          String genDigits(int n) {
            const digits = '0123456789';
            final r = Random();
            return String.fromCharCodes(
              List.generate(
                n,
                (_) => digits.codeUnitAt(r.nextInt(digits.length)),
              ),
            );
          }

          return 'BB-${genLetters(4)}-${genDigits(4)}';
        }

        if (mappingDocExists &&
            (mappedIdFromMapping != null && mappedIdFromMapping.isNotEmpty)) {
          final mappedId = mappedIdFromMapping;
          bool ok = false;
          try {
            await FirebaseFirestore.instance.runTransaction((tx) async {
              final mappingRef = FirebaseFirestore.instance
                  .collection('userEmails')
                  .doc(emailKey);
              final userRef = usersCol.doc(mappedId);
              final mSnap = await tx.get(mappingRef);
              final uSnap = await tx.get(userRef);
              Map<String, dynamic> newData = {
                'uid': uid,
                'email': email,
                'emailLower': emailKey,
                'dateCreated': FieldValue.serverTimestamp(),
              };
              if (!uSnap.exists) {
                accountNumber = ensureAccountNumber();
                newData['accountNumber'] = accountNumber;
                tx.set(userRef, newData);
              } else {
                final data = uSnap.data();
                accountNumber = ((data?['accountNumber']) ?? '').toString();
                tx.set(userRef, newData, SetOptions(merge: true));
              }
              final mappingData = {
                'userDocId': mappedId,
                'emailLower': emailKey,
                'email': email,
                'uid': uid,
                if (!mSnap.exists) 'createdAt': FieldValue.serverTimestamp(),
                'updatedAt': FieldValue.serverTimestamp(),
              };
              tx.set(mappingRef, mappingData, SetOptions(merge: true));
            });
            await box.put(userDocIdKey, mappedId);
            ok = true;
          } catch (_) {
            ok = false;
          }
          if (!ok || accountNumber.isEmpty) {
            try {
              await FirebaseFirestore.instance.runTransaction((tx) async {
                final mappingRef = FirebaseFirestore.instance
                    .collection('userEmails')
                    .doc(emailKey);
                final userRef = usersCol.doc(uid);
                final mSnap = await tx.get(mappingRef);
                final uSnap = await tx.get(userRef);
                Map<String, dynamic> newData = {
                  'uid': uid,
                  'email': email,
                  'emailLower': emailKey,
                  'dateCreated': FieldValue.serverTimestamp(),
                };
                if (!uSnap.exists) {
                  accountNumber = ensureAccountNumber();
                  newData['accountNumber'] = accountNumber;
                  tx.set(userRef, newData);
                } else {
                  final data = uSnap.data();
                  accountNumber = ((data?['accountNumber']) ?? '').toString();
                  tx.set(userRef, newData, SetOptions(merge: true));
                }
                final mappingData = {
                  'userDocId': uid,
                  'emailLower': emailKey,
                  'email': email,
                  'uid': uid,
                  if (!mSnap.exists) 'createdAt': FieldValue.serverTimestamp(),
                  'updatedAt': FieldValue.serverTimestamp(),
                };
                tx.set(mappingRef, mappingData, SetOptions(merge: true));
              });
              await box.put(userDocIdKey, uid);
            } catch (_) {}
          }
          try {
            if (accountNumber.isNotEmpty) {
              await box.put(personalKey, accountNumber);
              wrotePersonalThisSession = true;
            }
          } catch (_) {}
        } else {
          final proposedId = uid;
          bool claimed = false;
          try {
            await FirebaseFirestore.instance.runTransaction((tx) async {
              final mappingRef = FirebaseFirestore.instance
                  .collection('userEmails')
                  .doc(emailKey);
              final mSnap = await tx.get(mappingRef);
              if (mSnap.exists) {
                return;
              }
              final userRef = usersCol.doc(proposedId);
              final uSnap = await tx.get(userRef);
              if (!uSnap.exists) {
                accountNumber = ensureAccountNumber();
                tx.set(userRef, {
                  'uid': uid,
                  'email': email,
                  'emailLower': emailKey,
                  'accountNumber': accountNumber,
                  'dateCreated': FieldValue.serverTimestamp(),
                });
              } else {
                final data = uSnap.data();
                accountNumber = ((data?['accountNumber']) ?? '').toString();
                tx.set(userRef, {
                  'uid': uid,
                  'email': email,
                  'emailLower': emailKey,
                  if ((data?['dateCreated']) == null)
                    'dateCreated': FieldValue.serverTimestamp(),
                }, SetOptions(merge: true));
              }
              tx.set(mappingRef, {
                'userDocId': proposedId,
                'emailLower': emailKey,
                'email': email,
                'uid': uid,
                'createdAt': FieldValue.serverTimestamp(),
                'updatedAt': FieldValue.serverTimestamp(),
              });
              claimed = true;
            });
          } catch (_) {}
          if (claimed) {
            await box.put(userDocIdKey, proposedId);
            try {
              if (accountNumber.isNotEmpty) {
                await box.put(personalKey, accountNumber);
                wrotePersonalThisSession = true;
              }
            } catch (_) {}
          } else {
            try {
              final mappingSnap = await FirebaseFirestore.instance
                  .collection('userEmails')
                  .doc(emailKey)
                  .get();
              final mapped =
                  ((mappingSnap.data() ??
                              const <String, dynamic>{})['userDocId'] ??
                          '')
                      as String;
              if (mapped.isNotEmpty) {
                final chosen = await usersCol.doc(mapped).get();
                if (chosen.exists) {
                  final data = chosen.data() ?? <String, dynamic>{};
                  accountNumber = (data['accountNumber'] ?? '').toString();
                  await chosen.reference.set({
                    'uid': uid,
                    'email': email,
                    'emailLower': emailKey,
                    if ((data['dateCreated']) == null)
                      'dateCreated': FieldValue.serverTimestamp(),
                  }, SetOptions(merge: true));
                  await box.put(userDocIdKey, mapped);
                  try {
                    if (accountNumber.isNotEmpty) {
                      await box.put(personalKey, accountNumber);
                      wrotePersonalThisSession = true;
                    }
                  } catch (_) {}
                }
              }
            } catch (_) {}
          }
        }
      }
    } catch (e) {
      if (e == '_skip_adoption_') {
        // no-op: proceed
      } else if (storedPersonal != null && storedPersonal.isNotEmpty) {
        accountNumber = storedPersonal;
      } else {
        // Stay empty to avoid offline duplicates
      }
    }

    // Post-adoption summary for diagnostics
    try {
      final storedPersonal = box.get('personalAccountNumber_$uid');
      debugPrint(
        'BB post-adoption: uid=$uid email=$email personal=$accountNumber storedPersonal=$storedPersonal wroteThisSession=$wrotePersonalThisSession',
      );
    } catch (_) {}

    // Client-side backfill: ensure our member profile (email/displayName)
    // exists for accounts we belong to. This mirrors the server backfill and
    // helps owners see Gmail in members subcollection without extra lookups.
    try {
      final accsByMember = await FirebaseFirestore.instance
          .collection('accounts')
          .where('members', arrayContains: uid)
          .limit(25)
          .get();
      final accsByOwner = await FirebaseFirestore.instance
          .collection('accounts')
          .where('createdBy', isEqualTo: uid)
          .limit(25)
          .get();
      // Include legacy ownership by email for pre-adoption accounts
      List<QueryDocumentSnapshot<Map<String, dynamic>>> ownerByEmailDocs =
          const [];
      try {
        final q = await FirebaseFirestore.instance
            .collection('accounts')
            .where('createdByEmail', isEqualTo: email)
            .limit(25)
            .get();
        ownerByEmailDocs = q.docs;
      } catch (_) {}
      final ids = {
        ...accsByMember.docs.map((d) => d.id),
        ...accsByOwner.docs.map((d) => d.id),
        ...ownerByEmailDocs.map((d) => d.id),
      };
      for (final id in ids) {
        try {
          final repo = SharedAccountRepository(accountId: id, uid: uid);
          await repo.ensureMembership(displayName: displayName, email: email);
        } catch (_) {}
      }
    } catch (_) {}

    // If we just resolved a personal accountNumber this session, override any
    // previously saved active to open personal first (unless explicitly hidden).
    if (wrotePersonalThisSession &&
        accountNumber.isNotEmpty &&
        !hidden.contains(accountNumber)) {
      bool canPreferPersonal = false;
      try {
        final s = await FirebaseFirestore.instance
            .collection('accounts')
            .doc(accountNumber)
            .get();
        if (s.exists) {
          final d = s.data();
          final cb = ((d ?? const <String, dynamic>{})['createdBy'] ?? '')
              .toString();
          final cbe = ((d ?? const <String, dynamic>{})['createdByEmail'] ?? '')
              .toString();
          final cbel =
              ((d ?? const <String, dynamic>{})['createdByEmailLower'] ?? '')
                  .toString();
          final mems =
              ((d ?? const <String, dynamic>{})['members'] as List?)
                  ?.whereType<dynamic>()
                  .map((e) => e.toString())
                  .toList() ??
              const <String>[];
          canPreferPersonal =
              (cb.isNotEmpty && cb == uid) ||
              (cbe.isNotEmpty && cbe.toLowerCase() == emailLowerForCompare) ||
              (cbel.isNotEmpty && cbel == emailLowerForCompare) ||
              mems.contains(uid);
        }
      } catch (_) {}
      if (canPreferPersonal && active != accountNumber) {
        active = accountNumber;
        if (!savedAccounts.contains(accountNumber)) {
          savedAccounts.add(accountNumber);
        }
        await box.put(linkedKey, savedAccounts);
        await box.put(activeKey, active);
        debugPrint('BB init: override active to personal=$accountNumber');
      } else {
        debugPrint(
          'BB init: personal exists?=$canPreferPersonal; not overriding active',
        );
      }
    }

    // 2) Load existing accounts for this user; include personal accountNumber
    if (active == null) {
      try {
        final q1 = await FirebaseFirestore.instance
            .collection('accounts')
            .where('members', arrayContains: uid)
            .limit(10)
            .get();
        var docs = q1.docs;
        if (docs.isEmpty) {
          final q2 = await FirebaseFirestore.instance
              .collection('accounts')
              .where('createdBy', isEqualTo: uid)
              .limit(10)
              .get();
          docs = q2.docs;
        }
        // Also consider legacy ownership by email for older accounts
        if (docs.isEmpty) {
          try {
            final q3 = await FirebaseFirestore.instance
                .collection('accounts')
                .where('createdByEmail', isEqualTo: email)
                .limit(10)
                .get();
            if (q3.docs.isNotEmpty) {
              docs = q3.docs;
            }
          } catch (_) {}
          if (docs.isEmpty) {
            try {
              final q3b = await FirebaseFirestore.instance
                  .collection('accounts')
                  .where('createdByEmailLower', isEqualTo: emailLowerForCompare)
                  .limit(10)
                  .get();
              if (q3b.docs.isNotEmpty) {
                docs = q3b.docs;
              }
            } catch (_) {}
          }
        }
        // Keep original order of fetched account ids (member/owner)
        final fetchedOrderedRaw = docs.map((d) => d.id).toList();
        // Respect local hidden list for default selection purposes
        final fetchedOrdered = fetchedOrderedRaw
            .where((id) => !hidden.contains(id))
            .toList();
        debugPrint(
          'BB init: personal=$accountNumber hidden=${hidden.toList()}',
        );
        debugPrint(
          'BB init: fetchedOrdered=$fetchedOrdered (raw=$fetchedOrderedRaw)',
        );
        // Append personal accountNumber to the end only if it exists (avoid phantom IDs)
        if (accountNumber.isNotEmpty &&
            !fetchedOrdered.contains(accountNumber)) {
          try {
            final s = await FirebaseFirestore.instance
                .collection('accounts')
                .doc(accountNumber)
                .get();
            if (s.exists) {
              fetchedOrdered.add(accountNumber);
            }
          } catch (_) {}
        }
        if (fetchedOrdered.isNotEmpty) {
          // Always prefer personal when known and not hidden to provision it first
          if (wrotePersonalThisSession) {
            final canUsePersonal =
                accountNumber.isNotEmpty &&
                fetchedOrdered.contains(accountNumber);
            if (canUsePersonal) {
              active = accountNumber;
            }
          }
          if (active == null || !savedAccounts.contains(active)) {
            final canUsePersonal =
                accountNumber.isNotEmpty &&
                fetchedOrdered.contains(accountNumber);
            if (canUsePersonal) {
              active = accountNumber;
            } else {
              final real = fetchedOrdered
                  .where((id) => id != accountNumber)
                  .toList();
              active = real.isNotEmpty ? real.first : fetchedOrdered.first;
            }
          }
          debugPrint('BB init: chosenActive=$active');
          // Do NOT overwrite the user's curated list; only ensure the chosen
          // active exists in it and remove any hidden entries.
          final curated = <String>{
            ...savedAccounts.where((id) => !hidden.contains(id)),
            // Persist fetched account ids into the saved list for provider checks
            ...fetchedOrdered.where((id) => !hidden.contains(id)),
          };
          curated.add(active);
          // Maintain a small stable order: keep existing order, then append others
          final existingOrder = savedAccounts.where(
            (id) => curated.contains(id),
          );
          final extras = curated.difference(existingOrder.toSet()).toList();
          final newSaved = [...existingOrder, ...extras];
          await box.put(linkedKey, newSaved);
          savedAccounts = newSaved;
          await box.put(activeKey, active);
          debugPrint(
            'BB init: persisted active to $activeKey=$active; linked=${newSaved.toList()}',
          );
        }
      } catch (_) {
        // Ignore; we'll provision locally if needed
      }
    }

    // 3) Avoid generating a new personal account offline. If we still don't
    // have an active account, try to use a known personal or any previously
    // saved account. Validate existence before selecting to avoid phantom IDs.
    if (active == null) {
      final candidate = accountNumber.isNotEmpty
          ? accountNumber
          : (storedPersonal ??
                (savedAccounts.isNotEmpty ? savedAccounts.first : ''));
      if (candidate.isNotEmpty) {
        bool exists = false;
        bool accessible = false;
        try {
          final snap = await FirebaseFirestore.instance
              .collection('accounts')
              .doc(candidate)
              .get();
          exists = snap.exists;
          if (exists) {
            final data = snap.data();
            final createdBy =
                ((data ?? const <String, dynamic>{})['createdBy'] ?? '')
                    .toString();
            final createdByEmail =
                ((data ?? const <String, dynamic>{})['createdByEmail'] ?? '')
                    .toString();
            final members =
                ((data ?? const <String, dynamic>{})['members'] as List?)
                    ?.whereType<dynamic>()
                    .map((e) => e.toString())
                    .toList() ??
                const <String>[];
            accessible =
                (createdBy.isNotEmpty && createdBy == uid) ||
                (createdByEmail.isNotEmpty &&
                    createdByEmail.toLowerCase() == emailLowerForCompare) ||
                members.contains(uid);
          }
        } catch (_) {}
        if ((!exists || !accessible) && savedAccounts.isNotEmpty) {
          // Prefer a known existing saved account (assumed valid from earlier fetch)
          // Find first accessible saved account
          for (final id in savedAccounts) {
            try {
              final s = await FirebaseFirestore.instance
                  .collection('accounts')
                  .doc(id)
                  .get();
              if (!s.exists) continue;
              final d = s.data();
              final cb = ((d ?? const <String, dynamic>{})['createdBy'] ?? '')
                  .toString();
              final cbe =
                  ((d ?? const <String, dynamic>{})['createdByEmail'] ?? '')
                      .toString();
              final mems =
                  ((d ?? const <String, dynamic>{})['members'] as List?)
                      ?.whereType<dynamic>()
                      .map((e) => e.toString())
                      .toList() ??
                  const <String>[];
              final ok =
                  (cb.isNotEmpty && cb == uid) ||
                  (cbe.isNotEmpty &&
                      cbe.toLowerCase() == emailLowerForCompare) ||
                  mems.contains(uid);
              if (ok) {
                active = id;
                break;
              }
            } catch (_) {}
          }
        } else if (exists && accessible) {
          active = candidate;
        }
        final a = active;
        if (a != null && a.isNotEmpty) {
          if (!savedAccounts.contains(a)) {
            savedAccounts.insert(0, a);
          }
          await box.put(linkedKey, savedAccounts);
          await box.put(activeKey, a);
        }
      }
    }

    // Persist merged list for device-wide bucket only; do not change per-user list
    final latestSaved = List<String>.from(box.get(linkedKey) ?? savedAccounts);
    final mergedForUser = <String>{...latestSaved};
    for (final k in box.keys) {
      if (k is String && k.startsWith('linkedAccounts_')) {
        final v = box.get(k);
        if (v is List && v.isNotEmpty) {
          mergedForUser.addAll(v.whereType<String>());
        }
      }
    }
    final legacy2 = box.get('linkedAccounts');
    if (legacy2 is List && legacy2.isNotEmpty) {
      mergedForUser.addAll(legacy2.whereType<String>());
    }
    final mergedList = mergedForUser.toList()..sort();
    // Do NOT overwrite the user's own linked list with the merged set.
    // Keep only their own per-user list in linkedKey to allow local removals to persist.
    final deviceKey = 'linkedAccounts_device';
    final devVal = box.get(deviceKey);
    final devSet = <String>{
      ...mergedList,
      if (devVal is List) ...devVal.whereType<String>(),
    };
    await box.put(deviceKey, devSet.toList()..sort());

    // Try selecting an accessible account from device-known list if none chosen yet
    if (active == null || active.trim().isEmpty) {
      final devCandidates = (devSet.toList()..sort());
      for (final id in devCandidates) {
        if (hidden.contains(id)) continue;
        try {
          final s = await FirebaseFirestore.instance
              .collection('accounts')
              .doc(id)
              .get();
          if (!s.exists) continue;
          final d = s.data();
          final cb = ((d ?? const <String, dynamic>{})['createdBy'] ?? '')
              .toString();
          final cbe = ((d ?? const <String, dynamic>{})['createdByEmail'] ?? '')
              .toString();
          final mems =
              ((d ?? const <String, dynamic>{})['members'] as List?)
                  ?.whereType<dynamic>()
                  .map((e) => e.toString())
                  .toList() ??
              const <String>[];
          final ok =
              (cb.isNotEmpty && cb == uid) ||
              (cbe.isNotEmpty && cbe.toLowerCase() == emailLowerForCompare) ||
              mems.contains(uid);
          if (ok) {
            active = id;
            // Ensure this id is in per-user linked list for consistency
            if (!savedAccounts.contains(id)) {
              savedAccounts.add(id);
              await box.put(linkedKey, savedAccounts);
            }
            await box.put(activeKey, active);
            debugPrint('BB init: device-known selected active=$active');
            break;
          }
        } catch (_) {}
      }
      // If still none, consider an optimistic pick from device-known.
      // IMPORTANT: If we already know the user's personal accountNumber, skip
      // this optimistic selection so that the first-login fallback below can
      // create/select the personal account instead of sticking to a stale,
      // inaccessible id from another user/session.
      if (active == null || active.trim().isEmpty) {
        if (accountNumber.isNotEmpty) {
          debugPrint(
            'BB init: skipping optimistic device-known pick; favoring personal provisioning',
          );
        } else {
          final fallback = devCandidates.firstWhere(
            (id) => !hidden.contains(id),
            orElse: () => '',
          );
          if (fallback.isNotEmpty) {
            active = fallback;
            if (!savedAccounts.contains(fallback)) {
              savedAccounts.add(fallback);
              await box.put(linkedKey, savedAccounts);
            }
            await box.put(activeKey, active);
            debugPrint('BB init: device-known optimistic active=$active');
          }
        }
      }
    }

    // Final fallback: if no active selected yet, force-select a sensible default
    // Prefer an account owned by this Gmail (createdByEmail) then personal account number,
    // but validate that the doc exists and is not hidden.
    if (active == null || active.trim().isEmpty) {
      String? forced;
      try {
        final q = await FirebaseFirestore.instance
            .collection('accounts')
            .where('createdByEmail', isEqualTo: email)
            .limit(1)
            .get();
        if (q.docs.isNotEmpty) forced = q.docs.first.id;
      } catch (_) {}
      if ((forced == null || forced.isEmpty)) {
        try {
          final q = await FirebaseFirestore.instance
              .collection('accounts')
              .where('createdByEmailLower', isEqualTo: emailLowerForCompare)
              .limit(1)
              .get();
          if (q.docs.isNotEmpty) forced = q.docs.first.id;
        } catch (_) {}
      }
      if ((forced == null || forced.isEmpty) &&
          accountNumber.isNotEmpty &&
          !hidden.contains(accountNumber)) {
        // Only force to personal if it exists
        try {
          final s = await FirebaseFirestore.instance
              .collection('accounts')
              .doc(accountNumber)
              .get();
          if (s.exists) {
            final d = s.data();
            final cb = ((d ?? const <String, dynamic>{})['createdBy'] ?? '')
                .toString();
            final cbe =
                ((d ?? const <String, dynamic>{})['createdByEmail'] ?? '')
                    .toString();
            final mems =
                ((d ?? const <String, dynamic>{})['members'] as List?)
                    ?.whereType<dynamic>()
                    .map((e) => e.toString())
                    .toList() ??
                const <String>[];
            final ok =
                (cb.isNotEmpty && cb == uid) ||
                (cbe.isNotEmpty && cbe.toLowerCase() == emailLowerForCompare) ||
                mems.contains(uid);
            forced = ok ? accountNumber : null;
          } else {
            forced = null;
          }
        } catch (_) {}
      }
      if (forced != null && forced.isNotEmpty) {
        active = forced;
        if (!savedAccounts.contains(forced)) {
          savedAccounts.add(forced);
          await box.put(linkedKey, savedAccounts);
        }
        await box.put(activeKey, forced);
        debugPrint('BB init: force-selected active=$forced');
      } else if (savedAccounts.isNotEmpty) {
        // As a last resort, use the first saved account that isn't hidden and is accessible
        String? fb;
        for (final id in savedAccounts) {
          if (hidden.contains(id)) continue;
          try {
            final s = await FirebaseFirestore.instance
                .collection('accounts')
                .doc(id)
                .get();
            if (!s.exists) continue;
            final d = s.data();
            final cb = ((d ?? const <String, dynamic>{})['createdBy'] ?? '')
                .toString();
            final cbe =
                ((d ?? const <String, dynamic>{})['createdByEmail'] ?? '')
                    .toString();
            final mems =
                ((d ?? const <String, dynamic>{})['members'] as List?)
                    ?.whereType<dynamic>()
                    .map((e) => e.toString())
                    .toList() ??
                const <String>[];
            final ok =
                (cb.isNotEmpty && cb == uid) ||
                (cbe.isNotEmpty && cbe.toLowerCase() == emailLowerForCompare) ||
                mems.contains(uid);
            if (ok) {
              fb = id;
              break;
            }
          } catch (_) {}
        }
        if (fb != null) {
          active = fb;
        }
        if (active != null && active.isNotEmpty) {
          await box.put(activeKey, active);
        }
        debugPrint('BB init: fallback-selected active=$active');
      }
    }

    // Final quick retry: if still no active, attempt a short accessible query selection
    if (active == null || active.trim().isEmpty) {
      try {
        String? pick;
        // Prefer membership
        try {
          final q1 = await FirebaseFirestore.instance
              .collection('accounts')
              .where('members', arrayContains: uid)
              .limit(1)
              .get();
          if (q1.docs.isNotEmpty) pick = q1.docs.first.id;
        } catch (_) {}
        // Then owner by uid
        if (pick == null) {
          try {
            final q2 = await FirebaseFirestore.instance
                .collection('accounts')
                .where('createdBy', isEqualTo: uid)
                .limit(1)
                .get();
            if (q2.docs.isNotEmpty) pick = q2.docs.first.id;
          } catch (_) {}
        }
        // Lastly owner by email (legacy)
        if (pick == null) {
          try {
            final q3 = await FirebaseFirestore.instance
                .collection('accounts')
                .where('createdByEmail', isEqualTo: email)
                .limit(1)
                .get();
            if (q3.docs.isNotEmpty) pick = q3.docs.first.id;
          } catch (_) {}
          if (pick == null) {
            try {
              final q3b = await FirebaseFirestore.instance
                  .collection('accounts')
                  .where('createdByEmailLower', isEqualTo: emailLowerForCompare)
                  .limit(1)
                  .get();
              if (q3b.docs.isNotEmpty) pick = q3b.docs.first.id;
            } catch (_) {}
          }
        }
        if (pick != null && pick.isNotEmpty) {
          active = pick;
          if (!savedAccounts.contains(pick)) {
            savedAccounts.add(pick);
            await box.put(linkedKey, savedAccounts);
          }
          await box.put(activeKey, pick);
          debugPrint('BB init: quick-retry selected active=$pick');
        }
      } catch (_) {}
    }

    // Broad-scan fallback: fetch a small batch and filter client-side using case-insensitive email
    if (active == null || active.trim().isEmpty) {
      try {
        final qs = await FirebaseFirestore.instance
            .collection('accounts')
            .limit(30)
            .get();
        for (final d in qs.docs) {
          final data = d.data();
          final cb = ((data)['createdBy'] ?? '').toString();
          final cbe = ((data)['createdByEmail'] ?? '').toString();
          final mems =
              ((data)['members'] as List?)
                  ?.whereType<dynamic>()
                  .map((e) => e.toString())
                  .toList() ??
              const <String>[];
          final ok =
              (cb.isNotEmpty && cb == uid) ||
              (cbe.isNotEmpty && cbe.toLowerCase() == emailLowerForCompare) ||
              mems.contains(uid);
          if (ok) {
            active = d.id;
            if (!savedAccounts.contains(d.id)) {
              savedAccounts.add(d.id);
              await box.put(linkedKey, savedAccounts);
            }
            await box.put(activeKey, d.id);
            debugPrint('BB init: broad-scan selected active=${d.id}');
            break;
          }
        }
      } catch (_) {}
    }

    if (!mounted) return;
    if (active == null || active.trim().isEmpty) {
      debugPrint('BB init: WARNING - no active account could be selected');
    }
    // First-login fallback: if we still have no active but we do know the user's
    // personal accountNumber, prefer selecting an existing owned/member account
    // before attempting to create. Only create if truly no existing account is found.
    if (active == null || active.trim().isEmpty) {
      if (accountNumber.isNotEmpty && !hidden.contains(accountNumber)) {
        try {
          final repo = SharedAccountRepository(
            accountId: accountNumber,
            uid: uid,
          );
          // Check if any existing account is already owned or joined by this user
          String? existing;
          try {
            final q1 = await FirebaseFirestore.instance
                .collection('accounts')
                .where('createdBy', isEqualTo: uid)
                .limit(1)
                .get();
            if (q1.docs.isNotEmpty) existing = q1.docs.first.id;
          } catch (_) {}
          if (existing == null) {
            try {
              final q2 = await FirebaseFirestore.instance
                  .collection('accounts')
                  .where('createdByEmailLower', isEqualTo: emailLowerForCompare)
                  .limit(1)
                  .get();
              if (q2.docs.isNotEmpty) existing = q2.docs.first.id;
            } catch (_) {}
          }
          if (existing == null) {
            try {
              final q3 = await FirebaseFirestore.instance
                  .collection('accounts')
                  .where('members', arrayContains: uid)
                  .limit(1)
                  .get();
              if (q3.docs.isNotEmpty) existing = q3.docs.first.id;
            } catch (_) {}
          }
          if (existing != null && existing.isNotEmpty) {
            active = existing;
          } else {
            final created = await repo.createPersonalAccount(email: email);
            active = accountNumber;
            debugPrint(
              'BB init: ensured personal exists (created=$created) and set active=$active',
            );
          }
          if (!savedAccounts.contains(accountNumber)) {
            savedAccounts.add(accountNumber);
            await box.put(linkedKey, savedAccounts);
          }
          await box.put(activeKey, active);
        } catch (_) {}
      }
    }
    // Use the latest per-user saved list for UI
    final finalSaved = List<String>.from(box.get(linkedKey) ?? savedAccounts);
    setState(() {
      isSignedIn = true;
      accountId = active;
      linkedAccounts = finalSaved;
    });

    // Eagerly init local notifications so permission prompt appears early
    try {
      await NotificationService().init();
    } catch (_) {}

    // Best-effort: register this device for push notifications (FCM)
    // so owner/member notifications can be delivered.
    try {
      await PushMessagingService().registerTokenIfPossible();
    } catch (_) {}
    // Start inbox listener for owner/member events (no Functions required)
    try {
      await InboxService().startForCurrentUser();
    } catch (_) {}
    // Start direct join-request watcher for accounts you own
    try {
      await JoinRequestWatcher().startForCurrentUser();
    } catch (_) {}

    // Reset navigation to main tabs
    _navKey.currentState?.pushAndRemoveUntil(
      PageRouteBuilder(
        pageBuilder: (_, __, ___) => MainTabsScaffold(
          activeAccountId: accountId,
          linkedAccounts: linkedAccounts,
          onSwitchAccount: (id) async {
            final box2 = await Hive.openBox('budgetBox');
            final uid2 = FirebaseAuth.instance.currentUser?.uid;
            final activeKey2 = uid2 != null ? 'accountId_$uid2' : 'accountId';
            await box2.put(activeKey2, id);
            if (mounted) setState(() => accountId = id);
          },
          onAccountsChanged: (list) async {
            final box2 = await Hive.openBox('budgetBox');
            final uid2 = FirebaseAuth.instance.currentUser?.uid;
            final linkedKey2 = uid2 != null
                ? 'linkedAccounts_$uid2'
                : 'linkedAccounts';
            await box2.put(linkedKey2, list);
            if (mounted) {
              setState(() => linkedAccounts = List<String>.from(list));
            }
          },
        ),
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
      ),
      (route) => false,
    );
  }

  @override
  void initState() {
    super.initState();
    _lastUid = FirebaseAuth.instance.currentUser?.uid;
    _bootstrapFromLocal();
    // Observe app lifecycle to perform refill on resume
    WidgetsBinding.instance.addObserver(this);
    // React to sign-in/sign-out
    _authSub = FirebaseAuth.instance.authStateChanges();
    _authSub.listen((user) async {
      final signedInNow = user != null;
      if (user != null) {
        _lastUid = user.uid;
      }
      if (mounted && signedInNow != isSignedIn) {
        setState(() => isSignedIn = signedInNow);
        if (!signedInNow) {
          // Clear any per-user active selection (kept per uid)
          final box = await Hive.openBox('budgetBox');
          final prevUid = _lastUid;
          if (prevUid != null) {
            // Keep linkedAccounts_<uid> to preserve device-known accounts for UI aggregation
            await box.delete('accountId_$prevUid');
          }
          _lastUid = null;
          setState(() => accountId = null);
          // Hard reset the navigation stack to LoginPage
          final ctx = _navKey.currentContext;
          if (ctx != null) {
            _navKey.currentState?.pushAndRemoveUntil(
              PageRouteBuilder(
                pageBuilder: (_, __, ___) => LoginPage(onSignIn: _afterSignIn),
                transitionDuration: Duration.zero,
                reverseTransitionDuration: Duration.zero,
              ),
              (route) => false,
            );
          }
        } else {
          // Signed in: no forced navigation here; onSignIn will handle provisioning and navigation.
        }
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.resumed) {
      // Run refill in background; throttle calls to avoid frequent runs
      Future.microtask(() async {
        try {
          final box = await Hive.openBox('budgetBox');
          final lastStr = box.get('resched_last_refill') as String?;
          final now = DateTime.now();
          if (lastStr != null) {
            try {
              final last = DateTime.parse(lastStr);
              if (now.difference(last) < const Duration(minutes: 2)) {
                // ignore: avoid_print
                print('[ReschedDebug] refill-on-resume skipped (throttle)');
                return;
              }
            } catch (_) {}
          }
          // ignore: avoid_print
          print('[ReschedDebug] refill-on-resume triggered');
          await refillScheduledFromPersistedPlans();
          await box.put('resched_last_refill', now.toIso8601String());
        } catch (e) {
          // ignore: avoid_print
          print('[ReschedDebug][ERROR] refill-on-resume failed: $e');
        }
      });
    }
  }

  Future<void> _bootstrapFromLocal() async {
    final box = await Hive.openBox('budgetBox');
    final user = FirebaseAuth.instance.currentUser;
    final uid = user?.uid;
    final linkedKey = uid != null ? 'linkedAccounts_$uid' : 'linkedAccounts';
    final activeKey = uid != null ? 'accountId_$uid' : 'accountId';
    List<String> savedAccounts = List<String>.from(box.get(linkedKey) ?? []);
    String? savedActive = box.get(activeKey) as String?;
    if (savedActive != null && savedActive.trim().isEmpty) {
      savedActive = null;
    }
    // If signed-in and empty cache, fetch accounts once (owner or member)
    if (uid != null && savedAccounts.isEmpty) {
      try {
        final q1 = await FirebaseFirestore.instance
            .collection('accounts')
            .where('members', arrayContains: uid)
            .limit(20)
            .get();
        final memberIds = q1.docs.map((d) => d.id);
        final q2 = await FirebaseFirestore.instance
            .collection('accounts')
            .where('createdBy', isEqualTo: uid)
            .limit(20)
            .get();
        final ownerIds = q2.docs.map((d) => d.id);
        // Also include legacy accounts owned by email (pre-adoption)
        Iterable<String> ownerByEmailIds = const <String>[];
        try {
          final q3 = await FirebaseFirestore.instance
              .collection('accounts')
              .where('createdByEmail', isEqualTo: user?.email ?? '')
              .limit(20)
              .get();
          ownerByEmailIds = q3.docs.map((d) => d.id);
        } catch (_) {}
        savedAccounts = {
          ...memberIds,
          ...ownerIds,
          ...ownerByEmailIds,
        }.toList();
        if (savedAccounts.isNotEmpty) {
          await box.put(linkedKey, savedAccounts);
          savedActive ??= savedAccounts.first;
          await box.put(activeKey, savedActive);
        }
      } catch (_) {}
    }
    if (mounted) {
      setState(() {
        linkedAccounts = savedAccounts;
        accountId =
            savedActive ??
            (savedAccounts.isNotEmpty ? savedAccounts.first : null);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(useMaterial3: true),
      navigatorKey: _navKey,
      home: isSignedIn
          ? MainTabsScaffold(
              activeAccountId: accountId,
              linkedAccounts: linkedAccounts,
              onSwitchAccount: (id) async {
                final box = await Hive.openBox('budgetBox');
                final uid = FirebaseAuth.instance.currentUser?.uid;
                final activeKey = uid != null ? 'accountId_$uid' : 'accountId';
                await box.put(activeKey, id);
                if (mounted) setState(() => accountId = id);
              },
              onAccountsChanged: (list) async {
                final box = await Hive.openBox('budgetBox');
                final uid = FirebaseAuth.instance.currentUser?.uid;
                final linkedKey = uid != null
                    ? 'linkedAccounts_$uid'
                    : 'linkedAccounts';
                await box.put(linkedKey, list);
                if (mounted) {
                  setState(() => linkedAccounts = List<String>.from(list));
                }
              },
            )
          : LoginPage(onSignIn: _afterSignIn),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Listen for notification taps and route to Bills
    NotificationService().onNotificationTap.listen((payload) {
      // Expected payload format: bill:<id> or bill:<name>
      // For now, just navigate to the Bills tab; selection behavior can be added in-page.
      final ctx = _navKey.currentContext;
      if (ctx == null) return;
      try {
        // If already on MainTabsScaffold, it exposes an API via an inherited method (optional).
        // Minimal: push a no-op route to ensure app is visible then rely on default tab restoration.
        // Real navigation to a specific record will require wiring a select/highlight API.
      } catch (_) {}
    });
  }
}

// Simple wrapper that renders the main tabs for the active account
class MainTabsScaffold extends StatelessWidget {
  final String? activeAccountId;
  final List<String> linkedAccounts;
  final Future<void> Function(String id) onSwitchAccount;
  final Future<void> Function(List<String> list) onAccountsChanged;
  const MainTabsScaffold({
    super.key,
    required this.activeAccountId,
    required this.linkedAccounts,
    required this.onSwitchAccount,
    required this.onAccountsChanged,
  });

  @override
  Widget build(BuildContext context) {
    if (activeAccountId == null) {
      // UI-level guard: if we have any linked accounts but no active yet, pick the first one.
      if (linkedAccounts.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          onSwitchAccount(linkedAccounts.first);
        });
      }
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    return MainTabsPageProvider(accountId: activeAccountId!);
  }
}

class LoginPage extends StatelessWidget {
  final VoidCallback onSignIn;
  const LoginPage({super.key, required this.onSignIn});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: AppGradientBackground(
        child: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 520),
                child: _GlassCard(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // Logo with safe sizing and BoxFit.contain to avoid clipping/stretching
                      LayoutBuilder(
                        builder: (context, c) {
                          final double maxW = c.maxWidth;
                          final double size = maxW.clamp(120, 200);
                          return Center(
                            child: TweenAnimationBuilder<double>(
                              duration: const Duration(milliseconds: 600),
                              curve: Curves.easeOutCubic,
                              tween: Tween(begin: 0.9, end: 1),
                              builder: (context, scale, child) =>
                                  Transform.scale(scale: scale, child: child),
                              child: Container(
                                width: size,
                                height: size,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  gradient: LinearGradient(
                                    colors: [
                                      Colors.white.withValues(alpha: 0.85),
                                      Colors.white.withValues(alpha: 0.65),
                                    ],
                                    begin: Alignment.topLeft,
                                    end: Alignment.bottomRight,
                                  ),
                                  boxShadow: [
                                    BoxShadow(
                                      color: Colors.black.withValues(
                                        alpha: 0.08,
                                      ),
                                      blurRadius: 22,
                                      offset: const Offset(0, 10),
                                    ),
                                  ],
                                ),
                                padding: const EdgeInsets.all(20),
                                child: ClipOval(
                                  child: Image.asset(
                                    'assets/app_logo.png',
                                    fit: BoxFit.contain,
                                    filterQuality: FilterQuality.high,
                                    errorBuilder:
                                        (context, error, stackTrace) => Icon(
                                          Icons.account_balance_wallet_rounded,
                                          size: size * 0.6,
                                          color: cs.primary,
                                        ),
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                      const SizedBox(height: 20),
                      Center(
                        child: Text(
                          'BudgetBuddy',
                          style: theme.textTheme.headlineSmall?.copyWith(
                            color: Colors.black87,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 0.2,
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Center(
                        child: Text(
                          'Smarter spending. Happier saving.',
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: Colors.black54,
                          ),
                          textAlign: TextAlign.center,
                        ),
                      ),
                      const SizedBox(height: 24),
                      SizedBox(
                        height: 52,
                        child: ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.white,
                            foregroundColor: Colors.black87,
                            elevation: 0,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(14),
                              side: BorderSide(
                                color: Colors.black.withValues(alpha: 0.08),
                              ),
                            ),
                          ),
                          onPressed: () async {
                            try {
                              final user = await AuthService()
                                  .signInWithGoogle();
                              if (user != null) onSignIn();
                            } catch (e) {
                              if (!context.mounted) return;
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text('Google Sign-In failed: $e'),
                                ),
                              );
                            }
                          },
                          icon: Image.asset('assets/g-logo.png', height: 22),
                          label: const Text(
                            'Sign in with Google',
                            textAlign: TextAlign.center,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// Minimal glassmorphic card used on the login screen
class _GlassCard extends StatelessWidget {
  const _GlassCard({required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(24),
      child: Stack(
        children: [
          // Frosted blur
          Positioned.fill(
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
              child: const SizedBox.expand(),
            ),
          ),
          // Translucent surface
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Colors.white.withValues(alpha: 0.50),
                  Colors.white.withValues(alpha: 0.36),
                ],
              ),
              borderRadius: BorderRadius.circular(24),
              border: Border.all(
                color: Colors.white.withValues(alpha: 0.5),
                width: 0.8,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.08),
                  blurRadius: 20,
                  offset: const Offset(0, 10),
                ),
              ],
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 24, 20, 20),
              child: child,
            ),
          ),
        ],
      ),
    );
  }
}

class AccountChooser extends StatefulWidget {
  final void Function(String accountId) onConfirmed;
  const AccountChooser({super.key, required this.onConfirmed});

  @override
  State<AccountChooser> createState() => _AccountChooserState();
}

class _AccountChooserState extends State<AccountChooser> {
  final TextEditingController _joinCtrl = TextEditingController();
  final TextEditingController _createCtrl = TextEditingController();
  bool _loading = false;
  String? _error;
  int _tab = 0; // 0 = Join, 1 = Create

  @override
  void initState() {
    super.initState();
    _createCtrl.text = _generateAccountId();
  }

  @override
  void dispose() {
    _joinCtrl.dispose();
    _createCtrl.dispose();
    super.dispose();
  }

  String _generateAccountId() {
    const letters = 'ABCDEFGHJKLMNPQRSTUVWXYZ';
    const digits = '23456789';
    final r = Random();
    String pick(int n, String chars) => String.fromCharCodes(
      List.generate(n, (_) => chars.codeUnitAt(r.nextInt(chars.length))),
    );
    final partA = pick(4, letters);
    final partB = pick(4, digits);
    return 'BB-$partA-$partB';
  }

  // _exists helper removed; join flow performs existence check directly.

  // _existsWithRetry removed; direct server check is used in Join flow.

  void _addRecent(Box box, String id) {
    final List<String> recent = List<String>.from(
      box.get('recentAccounts') ?? [],
    );
    recent.remove(id);
    recent.insert(0, id);
    if (recent.length > 5) recent.removeRange(5, recent.length);
    box.put('recentAccounts', recent);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final box = Hive.box('budgetBox');
    final List<String> recent = List<String>.from(
      box.get('recentAccounts') ?? [],
    );
    // Enforce account number format like BB-ABCD-1234
    final reg = RegExp(r'^BB-[A-Z]{4}-\d{4}$');
    bool formatOk(String s) => reg.hasMatch(s.trim().toUpperCase());
    return Scaffold(
      body: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [cs.surfaceContainerHighest, cs.primaryContainer],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
        ),
        child: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: Card(
                  elevation: 6,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: cs.primaryContainer,
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: const Icon(
                                Icons.groups_2_outlined,
                                size: 28,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                'Choose or Create Account',
                                style: Theme.of(context).textTheme.titleLarge
                                    ?.copyWith(fontWeight: FontWeight.w800),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'Join an existing shared BudgetBuddy account with its number, or create a new one to share later.',
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(color: Colors.black87),
                        ),
                        const SizedBox(height: 16),
                        if (recent.isNotEmpty) ...[
                          Text(
                            'Recent accounts',
                            style: Theme.of(context).textTheme.labelLarge,
                          ),
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              for (final id in recent)
                                ActionChip(
                                  label: Text(id),
                                  avatar: const Icon(Icons.history, size: 18),
                                  onPressed: () => setState(() {
                                    _tab = 0;
                                    _joinCtrl.text = id;
                                  }),
                                ),
                            ],
                          ),
                          const SizedBox(height: 12),
                        ],
                        SegmentedButton<int>(
                          segments: const [
                            ButtonSegment(
                              value: 0,
                              icon: Icon(Icons.login),
                              label: Text('Join existing'),
                            ),
                            ButtonSegment(
                              value: 1,
                              icon: Icon(Icons.add_circle_outline),
                              label: Text('Create new'),
                            ),
                          ],
                          selected: {_tab},
                          onSelectionChanged: (s) =>
                              setState(() => _tab = s.first),
                        ),
                        const SizedBox(height: 16),
                        if (_tab == 0) ...[
                          TextField(
                            controller: _joinCtrl,
                            textCapitalization: TextCapitalization.characters,
                            decoration: const InputDecoration(
                              labelText: 'Account number',
                              hintText: 'BB-ABCD-1234',
                              prefixIcon: Icon(
                                Icons.confirmation_number_outlined,
                              ),
                            ),
                            onChanged: (_) => setState(() {}),
                          ),
                          const SizedBox(height: 12),
                          FilledButton.icon(
                            icon: const Icon(Icons.check_circle_outline),
                            onPressed: _loading
                                ? null
                                : () async {
                                    FocusScope.of(context).unfocus();
                                    final id = _joinCtrl.text
                                        .trim()
                                        .toUpperCase();
                                    if (id.isEmpty) {
                                      setState(
                                        () => _error =
                                            'Please enter an account number.',
                                      );
                                      return;
                                    }
                                    if (!formatOk(id)) {
                                      setState(
                                        () => _error =
                                            'Format should be BB-ABCD-1234. You can still choose "Use anyway".',
                                      );
                                      return;
                                    }
                                    setState(() {
                                      _loading = true;
                                      _error = null;
                                    });
                                    try {
                                      final doc = await FirebaseFirestore
                                          .instance
                                          .collection('accounts')
                                          .doc(id)
                                          .get();
                                      final ok = doc.exists;
                                      if (!mounted) return;
                                      if (ok) {
                                        // No additional validation required

                                        // Allow joining any existing account (no joint/owner restriction)
                                        _addRecent(box, id);
                                        widget.onConfirmed(id);
                                      } else {
                                        setState(
                                          () => _error =
                                              'Account not found. Check the number or switch to Create.',
                                        );
                                      }
                                    } catch (e) {
                                      if (!mounted) return;
                                      setState(
                                        () => _error = 'Validation failed: $e',
                                      );
                                    } finally {
                                      if (mounted) {
                                        setState(() => _loading = false);
                                      }
                                    }
                                  },
                            label: const Text('Join account'),
                          ),
                          const SizedBox(height: 6),
                        ] else ...[
                          TextField(
                            controller: _createCtrl,
                            textCapitalization: TextCapitalization.characters,
                            decoration: const InputDecoration(
                              labelText: 'New account number',
                              hintText: 'Customize or use suggested',
                              prefixIcon: Icon(Icons.badge_outlined),
                            ),
                            onChanged: (_) => setState(() {}),
                          ),
                          const SizedBox(height: 8),
                          SizedBox(
                            width: double.infinity,
                            child: FilledButton.icon(
                              icon: const Icon(
                                Icons.playlist_add_check_circle_outlined,
                              ),
                              onPressed: _loading
                                  ? null
                                  : () async {
                                      FocusScope.of(context).unfocus();
                                      final id = _createCtrl.text
                                          .trim()
                                          .toUpperCase();
                                      if (id.isEmpty) {
                                        setState(
                                          () => _error =
                                              'Please enter an account number.',
                                        );
                                        return;
                                      }
                                      if (!formatOk(id)) {
                                        setState(
                                          () => _error =
                                              'Format should be BB-ABCD-1234.',
                                        );
                                        return;
                                      }
                                      setState(() {
                                        _loading = true;
                                        _error = null;
                                      });
                                      // Temporary: skip Firestore existence check to allow testing without backend
                                      _addRecent(box, id);
                                      if (!mounted) return;
                                      widget.onConfirmed(id);
                                      if (mounted) {
                                        setState(() => _loading = false);
                                      }
                                    },
                              label: const Text('Create'),
                            ),
                          ),
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 12,
                            runSpacing: 8,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              OutlinedButton.icon(
                                onPressed: _loading
                                    ? null
                                    : () => setState(
                                        () => _createCtrl.text =
                                            _generateAccountId(),
                                      ),
                                icon: const Icon(Icons.refresh),
                                label: const Text('Suggest'),
                              ),
                              OutlinedButton.icon(
                                onPressed: () async {
                                  await Clipboard.setData(
                                    ClipboardData(
                                      text: _createCtrl.text
                                          .trim()
                                          .toUpperCase(),
                                    ),
                                  );
                                  if (!mounted) return;
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                      content: Text('Account number copied'),
                                    ),
                                  );
                                },
                                icon: const Icon(Icons.copy_all_outlined),
                                label: const Text('Copy'),
                              ),
                              IconButton.filledTonal(
                                tooltip: 'Share',
                                onPressed: () async {
                                  final id = _createCtrl.text
                                      .trim()
                                      .toUpperCase();
                                  await Share.share(
                                    'Join my BudgetBuddy account: $id',
                                  );
                                },
                                icon: const Icon(Icons.share_outlined),
                              ),
                            ],
                          ),
                        ],
                        if (_error != null) ...[
                          const SizedBox(height: 12),
                          Text(
                            _error!,
                            style: const TextStyle(color: Colors.red),
                          ),
                        ],
                        const SizedBox(height: 8),
                        if (_loading)
                          const LinearProgressIndicator(minHeight: 2),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class MainTabsPageProvider extends StatefulWidget {
  final String accountId;
  const MainTabsPageProvider({super.key, required this.accountId});

  @override
  State<MainTabsPageProvider> createState() => _MainTabsPageProviderState();
}

class _MainTabsPageProviderState extends State<MainTabsPageProvider> {
  bool _ready = false;
  String? _ensureError;
  bool _ensureStarted = false;

  @override
  void initState() {
    super.initState();
    _ensure();
  }

  Future<void> _ensure() async {
    if (_ensureStarted) return;
    _ensureStarted = true;
    final user = FirebaseAuth.instance.currentUser!;
    try {
      final repo = SharedAccountRepository(
        accountId: widget.accountId,
        uid: user.uid,
      );
      // If this is the user's personal account number and it doesn't exist,
      // do NOT auto-create it here. Creation must be an explicit user action.
      // We also never auto-adopt a random opened id as personal. This avoids
      // accidental duplicates.
      bool isPersonal = false;
      try {
        final box = await Hive.openBox('budgetBox');
        final personalKey = 'personalAccountNumber_${user.uid}';
        final localPersonal = (box.get(personalKey) as String?) ?? '';
        debugPrint(
          'Ensure[Provider]: accountId=${widget.accountId} localPersonal=$localPersonal',
        );
        if (localPersonal.isNotEmpty && localPersonal == widget.accountId) {
          isPersonal = true;
        } else {
          // Best-effort fetch from users/<uid>
          try {
            final u = await FirebaseFirestore.instance
                .collection('users')
                .doc(user.uid)
                .get();
            final accNum = ((u.data()?['accountNumber']) ?? '').toString();
            debugPrint('Ensure[Provider]: userDoc.accountNumber=$accNum');
            if (accNum.isNotEmpty && accNum == widget.accountId) {
              isPersonal = true;
            }
          } catch (_) {}
        }
      } catch (_) {}

      // Check if account exists; do not create implicitly
      Map<String, dynamic>? exists;
      try {
        exists = await repo.getAccountOnce();
      } catch (_) {}
      debugPrint(
        'Ensure[Provider]: exists? ${exists != null} isPersonal=$isPersonal',
      );
      if (exists != null) {
        // Only ensure membership if the account exists
        await repo.ensureMembership(
          displayName: user.displayName,
          email: user.email,
        );
      } else {
        if (isPersonal) {
          // Before creating, avoid collection queries (denied by rules). Instead, scan known ids from Hive
          // and validate with document get() which is permitted by rules for existence.
          bool hasAnyAccessible = false;
          try {
            final box = await Hive.openBox('budgetBox');
            final linkedKey = 'linkedAccounts_${user.uid}';
            final deviceKey = 'linkedAccounts_device';
            final List<String> perUser = List<String>.from(
              box.get(linkedKey) ?? [],
            );
            final List<String> device = List<String>.from(
              box.get(deviceKey) ?? [],
            );
            final candidates = <String>{...perUser, ...device}.toList()..sort();
            for (final id in candidates) {
              try {
                final s = await FirebaseFirestore.instance
                    .collection('accounts')
                    .doc(id)
                    .get();
                if (!s.exists) continue;
                final d = s.data();
                final cb = ((d ?? const <String, dynamic>{})['createdBy'] ?? '')
                    .toString();
                final cbe =
                    ((d ?? const <String, dynamic>{})['createdByEmail'] ?? '')
                        .toString();
                final cbel =
                    ((d ?? const <String, dynamic>{})['createdByEmailLower'] ??
                            '')
                        .toString();
                final mems =
                    ((d ?? const <String, dynamic>{})['members'] as List?)
                        ?.whereType<dynamic>()
                        .map((e) => e.toString())
                        .toList() ??
                    const <String>[];
                final ok =
                    (cb.isNotEmpty && cb == user.uid) ||
                    (cbe.isNotEmpty &&
                        cbe.toLowerCase() ==
                            (user.email ?? '').toLowerCase()) ||
                    (cbel.isNotEmpty &&
                        cbel == (user.email ?? '').toLowerCase()) ||
                    mems.contains(user.uid);
                if (ok) {
                  hasAnyAccessible = true;
                  break;
                }
              } catch (_) {}
            }
          } catch (_) {}
          if (hasAnyAccessible) {
            debugPrint(
              'Ensure[Provider]: found existing accessible account; skipping auto-create for personal ${widget.accountId}',
            );
            // Optionally show a hint to switch accounts
            if (mounted) {
              try {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text(
                      'Existing account found. Use Switch to select it.',
                    ),
                  ),
                );
              } catch (_) {}
            }
          } else {
            // No accessible accounts exist: create the personal now.
            try {
              final created = await repo.createPersonalAccount(
                email: user.email,
              );
              if (created) {
                debugPrint(
                  'Ensure[Provider]: auto-created personal ${widget.accountId}',
                );
              } else {
                debugPrint(
                  'Ensure[Provider]: personal already existed (no-op) ${widget.accountId}',
                );
              }
              await repo.ensureMembership(
                displayName: user.displayName,
                email: user.email,
              );
            } catch (e) {
              debugPrint(
                'Ensure[Provider]: failed to auto-create personal: $e',
              );
            }
          }
        } else {
          // Non-personal id: do not auto-create
          debugPrint(
            'Ensure[Provider]: account not found and not personal; skipping auto-create for ${widget.accountId}',
          );
        }
      }
    } catch (_) {
      // Allow navigation even if Firebase is not configured yet, but keep why.
      try {
        rethrow;
      } catch (e, st) {
        // If user chose an account they don't own and it's not joint/approved,
        // show a warning but don't block app shell; user can switch or create.
        _ensureError = 'Cloud join failed: $e';
        // Log details for debugging in console
        // ignore: avoid_print
        print(_ensureError);
        // ignore: avoid_print
        print(st);
      } finally {
        if (mounted) setState(() => _ready = true);
      }
    }
    if (mounted) setState(() => _ready = true);
  }

  @override
  Widget build(BuildContext context) {
    if (!_ready) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    return MainTabsPage(accountId: widget.accountId);
  }
}
