import 'package:flutter/material.dart';
import 'package:hive/hive.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'services/notification_service.dart';
import 'services/user_prefs_service.dart';
import 'services/shared_account_repository.dart';

class ManageAccountsPage extends StatefulWidget {
  const ManageAccountsPage({super.key});
  @override
  State<ManageAccountsPage> createState() => _ManageAccountsPageState();
}

class _ManageAccountsPageState extends State<ManageAccountsPage> {
  late Box box;
  // Display list (union of curated + device-known, minus hidden)
  List<String> accounts = [];
  // Curated per-user list that we persist to Hive; never include device-known extras
  List<String> userAccounts = [];
  Map<String, String> aliases = {};
  String? active;
  Set<String> hidden = <String>{};

  @override
  void initState() {
    super.initState();
    box = Hive.box('budgetBox');
    final uid = FirebaseAuth.instance.currentUser?.uid;
    final linkedKey = uid != null ? 'linkedAccounts_$uid' : 'linkedAccounts';
    final aliasesKey = uid != null ? 'accountAliases_$uid' : 'accountAliases';
    final hiddenKey = uid != null ? 'hiddenAccounts_$uid' : 'hiddenAccounts';
    // Read per-user with migration from legacy global keys
    final laUser = box.get(linkedKey);
    userAccounts = (laUser is List)
        ? laUser.whereType<String>().toList()
        : <String>[];
    // Read active before computing the final set (we'll ensure it's included)
    active =
        (uid != null
            ? box.get('accountId_$uid') as String?
            : box.get('accountId') as String?) ??
        box.get('accountId') as String?;
    // For display only, union with device-known list so previously used accounts are visible.
    final dev = box.get('linkedAccounts_device');
    final set = <String>{
      ...userAccounts,
      if (dev is List) ...dev.whereType<String>(),
    };
    // Load hidden set and filter it out from display
    final hv = box.get(hiddenKey);
    hidden = {if (hv is List) ...hv.whereType<String>()};
    set.removeAll(hidden);
    // Ensure active account shows up even if neither list includes it yet
    if ((active ?? '').isNotEmpty) set.add(active!);
    accounts = set.toList()..sort();
    final alUser = box.get(aliasesKey);
    if (alUser is Map && alUser.isNotEmpty) {
      aliases = Map<String, String>.from(
        alUser.map((k, v) => MapEntry(k.toString(), v.toString())),
      );
    } else {
      final alLegacy = box.get('accountAliases');
      aliases = Map<String, String>.from(
        (alLegacy as Map? ?? {}).map(
          (k, v) => MapEntry(k.toString(), v.toString()),
        ),
      );
      if (uid != null && aliases.isNotEmpty) box.put(aliasesKey, aliases);
    }
    // aliases and active already loaded
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Manage accounts'),
        actions: [
          IconButton(
            tooltip: 'Clean phantom personal',
            icon: const Icon(Icons.cleaning_services_outlined),
            onPressed: () async {
              final user = FirebaseAuth.instance.currentUser;
              if (user == null) return;
              try {
                final personalKey = 'personalAccountNumber_${user.uid}';
                final p = box.get(personalKey) as String?;
                if (p == null || p.isEmpty) {
                  if (!mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('No personal ID saved locally.'),
                    ),
                  );
                  return;
                }
                final snap = await FirebaseFirestore.instance
                    .collection('accounts')
                    .doc(p)
                    .get();
                if (snap.exists) {
                  if (!mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        'Personal ID $p exists in cloud; no cleanup needed.',
                      ),
                    ),
                  );
                  return;
                }
                // Remove from per-user curated list
                final linkedKey = 'linkedAccounts_${user.uid}';
                final la = box.get(linkedKey);
                final list = (la is List)
                    ? la.whereType<String>().toList()
                    : <String>[];
                list.removeWhere((e) => e == p);
                box.put(linkedKey, list);
                // Also remove from device-known cache to prevent re-appearing in union
                final devKey = 'linkedAccounts_device';
                final dv = box.get(devKey);
                if (dv is List) {
                  final devList = dv.whereType<String>().toList();
                  devList.removeWhere((e) => e == p);
                  box.put(devKey, devList);
                }
                // Clear aliases/hidden for this id
                final aliasesKey = 'accountAliases_${user.uid}';
                final al = box.get(aliasesKey);
                if (al is Map) {
                  final m = al.map(
                    (k, v) => MapEntry(k.toString(), v.toString()),
                  );
                  m.remove(p);
                  box.put(aliasesKey, m);
                }
                final hiddenKey = 'hiddenAccounts_${user.uid}';
                final hv = box.get(hiddenKey);
                if (hv is List) {
                  final h = hv.whereType<String>().toList();
                  h.removeWhere((e) => e == p);
                  box.put(hiddenKey, h);
                }
                // Clear local personal pointer
                await box.delete(personalKey);
                // Update current page state lists
                setState(() {
                  userAccounts = list;
                  accounts.removeWhere((e) => e == p);
                  if (active == p) {
                    active = accounts.isNotEmpty ? accounts.first : null;
                  }
                });
                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      'Removed phantom personal ID $p from this device.',
                    ),
                  ),
                );
              } catch (e) {
                if (!mounted) return;
                ScaffoldMessenger.of(
                  context,
                ).showSnackBar(SnackBar(content: Text('Cleanup failed: $e')));
              }
            },
          ),
          IconButton(
            tooltip: 'View members (emails)',
            icon: const Icon(Icons.group_outlined),
            onPressed: () async {
              final id = active;
              if (id == null || id.isEmpty) return;
              try {
                final qs = await FirebaseFirestore.instance
                    .collection('accounts')
                    .doc(id)
                    .collection('members')
                    .orderBy('updatedAt', descending: true)
                    .limit(100)
                    .get();
                final items = qs.docs
                    .map((d) => {'uid': d.id, ...d.data()})
                    .toList();
                if (!mounted) return;
                await showDialog(
                  context: context,
                  builder: (ctx) {
                    return AlertDialog(
                      title: Text('Members of $id'),
                      content: SizedBox(
                        width: 480,
                        child: items.isEmpty
                            ? const Text(
                                'No members found. Open the account once as each member or run Backfill to populate emails.',
                              )
                            : Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const SizedBox(height: 8),
                                  Flexible(
                                    child: ListView.separated(
                                      shrinkWrap: true,
                                      itemCount: items.length,
                                      separatorBuilder: (_, __) =>
                                          const Divider(height: 1),
                                      itemBuilder: (c, i) {
                                        final it = items[i];
                                        final uid = (it['uid'] ?? '')
                                            .toString();
                                        final email = (it['email'] ?? '')
                                            .toString();
                                        final name = (it['displayName'] ?? '')
                                            .toString();
                                        return ListTile(
                                          leading: const Icon(
                                            Icons.person_outline,
                                          ),
                                          title: Text(
                                            name.isNotEmpty ? name : uid,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                          subtitle: Text(
                                            email.isNotEmpty ? email : uid,
                                          ),
                                        );
                                      },
                                    ),
                                  ),
                                ],
                              ),
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.of(ctx).pop(),
                          child: const Text('Close'),
                        ),
                      ],
                    );
                  },
                );
              } catch (e) {
                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('Failed to load members: $e')),
                );
              }
            },
          ),
          IconButton(
            tooltip: 'Adopt ownership',
            icon: const Icon(Icons.verified_user_outlined),
            onPressed: () async {
              final id = active;
              final user = FirebaseAuth.instance.currentUser;
              if (id == null || id.isEmpty || user == null) return;
              try {
                final repo = SharedAccountRepository(
                  accountId: id,
                  uid: user.uid,
                );
                await repo.adoptOwnershipIfEmailMatches(user.email);
                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('Ownership adopted.')),
                );
              } catch (e) {
                if (!mounted) return;
                ScaffoldMessenger.of(
                  context,
                ).showSnackBar(SnackBar(content: Text('Adopt failed: $e')));
              }
            },
          ),
          IconButton(
            tooltip: 'Backfill member info (owner)',
            icon: const Icon(Icons.manage_accounts_outlined),
            onPressed: () async {
              final uid = FirebaseAuth.instance.currentUser?.uid;
              if (uid == null || active == null || active!.isEmpty) return;
              try {
                final repo = SharedAccountRepository(
                  accountId: active!,
                  uid: uid,
                );
                await repo.backfillAllMemberProfilesAsOwner();
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Backfill triggered. Check members again.'),
                    ),
                  );
                }
              } catch (e) {
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('Backfill failed: $e')),
                  );
                }
              }
            },
          ),
        ],
      ),
      body: ListView.separated(
        itemCount: accounts.length,
        separatorBuilder: (_, __) => const Divider(height: 1),
        itemBuilder: (ctx, i) {
          final id = accounts[i];
          final alias = aliases[id] ?? '';
          final isActive = id == active;
          return ListTile(
            leading: Icon(Icons.credit_card, color: cs.primary),
            title: Text(
              alias.isNotEmpty ? alias : id,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            subtitle: alias.isNotEmpty ? Text(id) : null,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isActive)
                  const Icon(Icons.check_circle, color: Colors.green),
                IconButton(
                  tooltip: 'Rename',
                  icon: const Icon(Icons.edit_outlined),
                  onPressed: () async {
                    final ctrl = TextEditingController(text: aliases[id] ?? '');
                    final val = await showDialog<String>(
                      context: context,
                      builder: (d) => AlertDialog(
                        title: const Text('Rename alias'),
                        content: TextField(
                          controller: ctrl,
                          decoration: const InputDecoration(
                            hintText: 'Alias (optional)',
                          ),
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.of(d).pop(),
                            child: const Text('Cancel'),
                          ),
                          TextButton(
                            onPressed: () =>
                                Navigator.of(d).pop(ctrl.text.trim()),
                            child: const Text('Save'),
                          ),
                        ],
                      ),
                    );
                    if (val != null) {
                      setState(() {
                        if (val.isEmpty) {
                          aliases.remove(id);
                        } else {
                          aliases[id] = val;
                        }
                        final uid = FirebaseAuth.instance.currentUser?.uid;
                        final aliasesKey = uid != null
                            ? 'accountAliases_$uid'
                            : 'accountAliases';
                        box.put(aliasesKey, aliases);
                      });
                    }
                  },
                ),
                IconButton(
                  tooltip: 'Remove',
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () async {
                    final confirm = await showDialog<bool>(
                      context: context,
                      builder: (d) => AlertDialog(
                        title: const Text('Remove account'),
                        content: Text(
                          'Remove ${alias.isNotEmpty ? alias : id} from this device?',
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(d, false),
                            child: const Text('Cancel'),
                          ),
                          TextButton(
                            onPressed: () => Navigator.pop(d, true),
                            child: const Text('Remove'),
                          ),
                        ],
                      ),
                    );
                    if (confirm == true) {
                      setState(() {
                        final removedId = accounts.removeAt(i);
                        aliases.remove(id);
                        final uid = FirebaseAuth.instance.currentUser?.uid;
                        final linkedKey = uid != null
                            ? 'linkedAccounts_$uid'
                            : 'linkedAccounts';
                        final aliasesKey = uid != null
                            ? 'accountAliases_$uid'
                            : 'accountAliases';
                        final activeKey = uid != null
                            ? 'accountId_$uid'
                            : 'accountId';
                        // Update curated per-user list without the removed id
                        userAccounts.remove(removedId);
                        box.put(linkedKey, userAccounts);
                        box.put(aliasesKey, aliases);
                        // Mark as hidden so union lists (Switch) also suppress it
                        final hiddenKey = uid != null
                            ? 'hiddenAccounts_$uid'
                            : 'hiddenAccounts';
                        final hv2 = box.get(hiddenKey);
                        final hset = <String>{
                          if (hv2 is List) ...hv2.whereType<String>(),
                        }..add(id);
                        box.put(hiddenKey, hset.toList());
                        // Sync to cloud so removals persist across reinstalls
                        // (best-effort; ignored on failure)
                        UserPrefsService.addHiddenAccount(id);
                        // Do NOT remove from device-wide cache; keep for union history
                        if (active == id) {
                          active = accounts.isNotEmpty ? accounts.first : null;
                          box.put(activeKey, active);
                        }
                      });
                    }
                  },
                ),
              ],
            ),
          );
        },
      ),
      floatingActionButton: FloatingActionButton.extended(
        heroTag: 'manage-accounts-fab',
        icon: const Icon(Icons.add),
        label: const Text('Add account'),
        onPressed: () async {
          final ctrl = TextEditingController();
          final id = await showDialog<String>(
            context: context,
            builder: (d) => AlertDialog(
              title: const Text('Add account ID'),
              content: TextField(
                controller: ctrl,
                decoration: const InputDecoration(hintText: 'BB-ABCD-1234'),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(d),
                  child: const Text('Cancel'),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(d, ctrl.text.trim()),
                  child: const Text('Add'),
                ),
              ],
            ),
          );
          if (id != null && id.isNotEmpty) {
            setState(() {
              if (!accounts.contains(id)) {
                // Update curated list first
                if (!userAccounts.contains(id)) {
                  userAccounts.add(id);
                }
                // Update display list
                accounts.add(id);
                accounts.sort();
                final uid = FirebaseAuth.instance.currentUser?.uid;
                final linkedKey = uid != null
                    ? 'linkedAccounts_$uid'
                    : 'linkedAccounts';
                // Persist curated per-user list only
                box.put(linkedKey, userAccounts);
                // Un-hide this id if previously removed locally
                final hiddenKey = uid != null
                    ? 'hiddenAccounts_$uid'
                    : 'hiddenAccounts';
                final hv2 = box.get(hiddenKey);
                final hset = <String>{
                  if (hv2 is List) ...hv2.whereType<String>(),
                }..remove(id);
                box.put(hiddenKey, hset.toList());
                // Also unhide in cloud (best-effort)
                UserPrefsService.removeHiddenAccount(id);
                // Update device-wide bucket for aggregation
                final deviceKey = 'linkedAccounts_device';
                final prevDev = box.get(deviceKey);
                final devSet = <String>{
                  if (prevDev is List) ...prevDev.whereType<String>(),
                }..add(id);
                box.put(deviceKey, devSet.toList()..sort());
              }
            });
            // Immediate local feedback notification
            try {
              await NotificationService().showNow(
                DateTime.now().millisecondsSinceEpoch & 0x7fffffff,
                title: 'Account added',
                body: 'You added account $id',
              );
            } catch (_) {}
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('Account added locally.')),
              );
            }
          }
        },
      ),
    );
  }
}
