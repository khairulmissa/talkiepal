import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import '../services/current_kid.dart';
import '../shared/assigned_homework_list.dart';

/// Optional Kid Dashboard route: the parent signs in and selects this child.
class KidHomeworkScreen extends StatelessWidget {
  const KidHomeworkScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    final childId = CurrentKid.id;
    return Scaffold(
      backgroundColor: const Color(0xFFFFFBF4),
      appBar: AppBar(
        title: const Text('My Homework'),
        backgroundColor: const Color(0xFFFFEFA8),
      ),
      body: uid == null || childId == null
          ? const Center(child: Text('Please select your child profile first.'))
          : _KidHomeworkBody(parentUid: uid, childId: childId),
    );
  }
}

class _KidHomeworkBody extends StatelessWidget {
  const _KidHomeworkBody({required this.parentUid, required this.childId});
  final String parentUid;
  final String childId;

  @override
  Widget build(BuildContext context) {
    final ref = FirebaseFirestore.instance.collection('users').doc(parentUid)
        .collection('children').doc(childId);
    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: ref.snapshots(),
      builder: (context, snapshot) {
        if (snapshot.hasError) return Center(child: Text('Unable to load homework: ${snapshot.error}'));
        if (!snapshot.hasData) return const Center(child: CircularProgressIndicator());
        final child = snapshot.data!.data();
        if (child == null) return const Center(child: Text('Child profile not found.'));
        final primary = (child['primaryTherapistId'] ?? '').toString().trim();
        final therapistId = primary.isNotEmpty ? primary : (child['assignedTherapistId'] ?? '').toString().trim();
        if (therapistId.isEmpty) return const Center(child: Text('No therapist assigned yet.'));
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            AssignedHomeworkList(
              key: ValueKey('${ref.path}/$therapistId'),
              childRef: ref,
              therapistId: therapistId,
              allowPractice: true,
            ),
          ],
        );
      },
    );
  }
}
