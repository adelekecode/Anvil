// Everyone this device has talked to.

import 'package:flutter/material.dart';

import '../models/anvil_event.dart';
import '../state/anvil_controller.dart';
import '../widgets/contact_tile.dart';
import 'peer_screen.dart';

class ConnectionsScreen extends StatelessWidget {
  const ConnectionsScreen({super.key, required this.controller});

  final AnvilController controller;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final contacts = controller.contacts;
        return Scaffold(
          appBar: AppBar(title: const Text('Connections')),
          body: contacts.isEmpty
              ? const Center(child: Text('Nobody yet'))
              : ListView.builder(
                  itemCount: contacts.length,
                  itemBuilder: (context, index) =>
                      contactTile(context, controller, contacts[index]),
                ),
        );
      },
    );
  }
}

/// One contact, wired up. Shared with the home screen, which shows the first few.
Widget contactTile(
    BuildContext context, AnvilController controller, Contact contact) {
  final nearby = controller.peerById(contact.peerId) != null;
  return ContactTile(
    contact: contact,
    nearby: nearby,
    onTap: () => Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            PeerScreen(controller: controller, fingerprint: contact.fingerprint),
      ),
    ),
    onCall: nearby ? () => controller.call(contact.peerId) : null,
  );
}
