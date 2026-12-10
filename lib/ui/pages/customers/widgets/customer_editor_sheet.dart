import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../../../models/customer.dart';
import '../../../../providers/customer_provider.dart';
import '../../../../services/data_sync_triggers.dart';
import '../../../../services/sync_event_bus.dart';
import '../../../design_system/app_tokens.dart';

/// Shared bottom-sheet editor for creating or updating a customer. Returns
/// the saved [Customer] on success, or null if cancelled.
Future<Customer?> showCustomerEditorSheet(
  BuildContext context, {
  required WidgetRef ref,
  Customer? existing,
}) async {
  return showModalBottomSheet<Customer>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (context) => _CustomerEditorSheet(ref: ref, existing: existing),
  );
}

class _CustomerEditorSheet extends StatefulWidget {
  final WidgetRef ref;
  final Customer? existing;
  const _CustomerEditorSheet({required this.ref, this.existing});

  @override
  State<_CustomerEditorSheet> createState() => _CustomerEditorSheetState();
}

class _CustomerEditorSheetState extends State<_CustomerEditorSheet> {
  late final TextEditingController _name;
  late final TextEditingController _phone;
  late final TextEditingController _email;
  late final TextEditingController _address;
  late final TextEditingController _notes;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final c = widget.existing;
    _name = TextEditingController(text: c?.name ?? '');
    _phone = TextEditingController(text: c?.phone ?? '');
    _email = TextEditingController(text: c?.email ?? '');
    _address = TextEditingController(text: c?.address ?? '');
    _notes = TextEditingController(text: c?.notes ?? '');
  }

  @override
  void dispose() {
    _name.dispose();
    _phone.dispose();
    _email.dispose();
    _address.dispose();
    _notes.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isEdit = widget.existing != null;
    return Padding(
      padding: EdgeInsets.only(
        left: AppTokens.space3,
        right: AppTokens.space3,
        top: AppTokens.space2,
        bottom: MediaQuery.of(context).viewInsets.bottom + AppTokens.space3,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              isEdit ? 'Edit Customer' : 'Add Customer',
              style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
            ),
            const SizedBox(height: AppTokens.space3),
            TextField(
              controller: _name,
              decoration: const InputDecoration(labelText: 'Full name'),
              textCapitalization: TextCapitalization.words,
            ),
            const SizedBox(height: AppTokens.space2),
            TextField(
              controller: _phone,
              decoration: const InputDecoration(labelText: 'Phone'),
              keyboardType: TextInputType.phone,
            ),
            const SizedBox(height: AppTokens.space2),
            TextField(
              controller: _email,
              decoration: const InputDecoration(labelText: 'Email'),
              keyboardType: TextInputType.emailAddress,
            ),
            const SizedBox(height: AppTokens.space2),
            TextField(
              controller: _address,
              decoration: const InputDecoration(labelText: 'Address'),
              maxLines: 2,
            ),
            const SizedBox(height: AppTokens.space2),
            TextField(
              controller: _notes,
              decoration: const InputDecoration(labelText: 'Notes'),
              maxLines: 3,
            ),
            const SizedBox(height: AppTokens.space3),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: _saving ? null : () => Navigator.pop(context),
                    child: const Text('Cancel'),
                  ),
                ),
                const SizedBox(width: AppTokens.space2),
                Expanded(
                  child: FilledButton(
                    onPressed: _saving ? null : _save,
                    child: Text(_saving
                        ? 'Saving...'
                        : (isEdit ? 'Save' : 'Add')),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _save() async {
    final name = _name.text.trim();
    if (name.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Name is required')),
      );
      return;
    }
    setState(() => _saving = true);
    final repo = widget.ref.read(customerRepositoryProvider);
    final now = DateTime.now();
    final existing = widget.existing;
    final customer = existing == null
        ? Customer(
            id: 'cust_${const Uuid().v4()}',
            name: name,
            phone: _nullIfEmpty(_phone.text),
            email: _nullIfEmpty(_email.text),
            address: _nullIfEmpty(_address.text),
            notes: _nullIfEmpty(_notes.text),
            joinDate: now,
            updatedAt: now,
          )
        : existing.copyWith(
            name: name,
            phone: _nullIfEmpty(_phone.text),
            email: _nullIfEmpty(_email.text),
            address: _nullIfEmpty(_address.text),
            notes: _nullIfEmpty(_notes.text),
            updatedAt: now,
          );
    final ok = existing == null
        ? await repo.insertCustomer(customer)
        : await repo.updateCustomer(customer);
    if (!mounted) return;
    setState(() => _saving = false);
    if (!ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Failed to save customer')),
      );
      return;
    }
    SyncEventBus.instance.emit(reason: 'customer_saved');
    DataSyncTriggers.trigger(reason: 'customer_saved');
    Navigator.pop(context, customer);
  }

  String? _nullIfEmpty(String s) {
    final t = s.trim();
    return t.isEmpty ? null : t;
  }
}
