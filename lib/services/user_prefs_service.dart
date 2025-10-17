import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

class UserPrefsService {
  static const String _collection = 'userPrefs';

  static Future<Set<String>> getHiddenAccounts() async {
    try {
      final uid = FirebaseAuth.instance.currentUser?.uid;
      if (uid == null) return <String>{};
      // Primary: userPrefs/<uid>
      final prefsDoc = await FirebaseFirestore.instance
          .collection(_collection)
          .doc(uid)
          .get();
      final pData = prefsDoc.data();
      Set<String> fromPrefs = <String>{};
      if (pData != null) {
        final val = pData['hiddenAccounts'];
        if (val is List) fromPrefs = val.whereType<String>().toSet();
      }
      // Fallback/merge: users/<uid>.hiddenAccounts (best-effort)
      try {
        final userDoc = await FirebaseFirestore.instance
            .collection('users')
            .doc(uid)
            .get();
        final uData = userDoc.data();
        if (uData != null && uData['hiddenAccounts'] is List) {
          final fromUsers = (uData['hiddenAccounts'] as List)
              .whereType<String>()
              .toSet();
          return {...fromPrefs, ...fromUsers};
        }
      } catch (_) {}
      return fromPrefs;
    } catch (_) {
      return <String>{};
    }
  }

  static Future<void> addHiddenAccount(String accountId) async {
    try {
      final uid = FirebaseAuth.instance.currentUser?.uid;
      if (uid == null) return;
      final ref = FirebaseFirestore.instance.collection(_collection).doc(uid);
      await ref.set({
        'hiddenAccounts': FieldValue.arrayUnion([accountId]),
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
      // Mirror onto users/<uid> for durability (best-effort)
      try {
        await FirebaseFirestore.instance.collection('users').doc(uid).set({
          'hiddenAccounts': FieldValue.arrayUnion([accountId]),
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      } catch (_) {}
    } catch (_) {
      // ignore; local Hive will still enforce hide within this device
    }
  }

  static Future<void> removeHiddenAccount(String accountId) async {
    try {
      final uid = FirebaseAuth.instance.currentUser?.uid;
      if (uid == null) return;
      final ref = FirebaseFirestore.instance.collection(_collection).doc(uid);
      await ref.set({
        'hiddenAccounts': FieldValue.arrayRemove([accountId]),
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
      // Mirror removal onto users/<uid>
      try {
        await FirebaseFirestore.instance.collection('users').doc(uid).set({
          'hiddenAccounts': FieldValue.arrayRemove([accountId]),
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      } catch (_) {}
    } catch (_) {
      // ignore
    }
  }
}
