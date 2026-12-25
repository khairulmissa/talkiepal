import 'package:flutter/material.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:flutter_facebook_auth/flutter_facebook_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import '../services/notification_service.dart';

import 'login_screen.dart';
import 'choose_role_screen.dart';
import 'user_profile_service.dart';
import 'widgets/entry_ui.dart';

class RegisterScreen extends StatefulWidget {
  const RegisterScreen({super.key});

  @override
  State<RegisterScreen> createState() => _RegisterScreenState();
}

class _RegisterScreenState extends State<RegisterScreen> {
  static const String googleWebClientId = '474037018699-a247c8o37ul98a1l87mis96d3fq9icku.apps.googleusercontent.com';

  final formKey = GlobalKey<FormState>();
  final emailController = TextEditingController();
  final usernameController = TextEditingController();
  final passwordController = TextEditingController();
  final rewritePasswordController = TextEditingController();
  bool isLoading = false;

  @override
  void dispose() {
    emailController.dispose();
    usernameController.dispose();
    passwordController.dispose();
    rewritePasswordController.dispose();
    super.dispose();
  }

  void showMessage(String message, {bool error = true}) {
    if (!mounted) return;
    showEntryMessage(context, message, error: error);
  }

  Future<void> _clearPreviousSession() async {
  if (FirebaseAuth.instance.currentUser == null) {
    return;
  }

  await NotificationService.instance.removeDeviceToken();
  await FirebaseAuth.instance.signOut();
}

  void goToRoleScreen() {
    if (!mounted) return;
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(
        settings: const RouteSettings(name: 'choose_role'),
        builder: (_) => const ChooseRoleScreen(),
      ),
      (route) => false,
    );
  }

  Future<void> _completeRegistration(
  User user, {
  String? username,
  }) async {
    await UserProfileService.syncUser(
      user,
      username: username,
    );

    final snapshot = await FirebaseFirestore.instance
        .collection('users')
        .doc(user.uid)
        .get();

    final data = snapshot.data() ?? <String, dynamic>{};

    final role = data['role'];
    final active = data['isActive'] == true;
    final accountStatus = (data['accountStatus'] ?? 'active')
        .toString()
        .toLowerCase()
        .trim();

    if (role != 'parent' ||
    !active ||
    accountStatus == 'suspended') {
    await _clearPreviousSession();

      showMessage(
        'Please use the correct login portal or contact the administrator.',
      );

      return;
    }

    await NotificationService.instance.registerDevice();

    goToRoleScreen();
  }

  String firebaseError(FirebaseAuthException e) {
    switch (e.code) {
      case 'email-already-in-use':
        return 'This email is already registered. Please sign in.';
      case 'weak-password':
        return 'Please use a stronger password.';
      case 'invalid-email':
        return 'Please enter a valid email address.';
      case 'account-exists-with-different-credential':
        return 'This email uses another sign-in method. Sign in with that method first.';
      case 'network-request-failed':
        return 'Network error. Check your internet connection.';
      case 'too-many-requests':
        return 'Too many attempts. Please try again later.';
      default:
        return e.message ?? 'Authentication failed. Please try again.';
    }
  }

  Future<void> register() async {
    if (isLoading || !(formKey.currentState?.validate() ?? false)) return;
    setState(() => isLoading = true);
    try {
    await _clearPreviousSession();

    final result = await FirebaseAuth.instance.createUserWithEmailAndPassword(
        email: emailController.text.trim(),
        password: passwordController.text,
      );
      final user = result.user;

      if (user == null) {
        throw StateError('No user returned by Firebase.');
      }

      await user.updateDisplayName(
        usernameController.text.trim(),
      );

      await _completeRegistration(
        user,
        username: usernameController.text.trim(),
      );
    } on FirebaseAuthException catch (e) {
      showMessage(firebaseError(e));
    } catch (e) {
      showMessage('Registration failed: $e');
    } finally {
      if (mounted) setState(() => isLoading = false);
    }
  }

  Future<void> registerWithGoogle() async {
    if (isLoading) return;
    setState(() => isLoading = true);
    try {
      final googleSignIn = GoogleSignIn.instance;
      await googleSignIn.initialize(serverClientId: googleWebClientId);
      final googleUser = await googleSignIn.authenticate();
      final googleAuth = googleUser.authentication;
      final idToken = googleAuth.idToken;
      if (idToken == null) {
        throw StateError('Google did not return an ID token. Check OAuth configuration.');
      }
      final credential = GoogleAuthProvider.credential(idToken: idToken);
      await _clearPreviousSession();
      final signedIn = await FirebaseAuth.instance.signInWithCredential(credential);
      final user = signedIn.user;
      if (user == null) {
        throw StateError('No user returned by Firebase.');
      }
      await _completeRegistration(user);
    } on FirebaseAuthException catch (e) {
      showMessage(firebaseError(e));
    } on GoogleSignInException catch (e) {
      if (e.code != GoogleSignInExceptionCode.canceled) {
        showMessage('Google sign-in failed: $e');
      }
    } catch (e) {
      showMessage('Google sign-in failed: $e');
    } finally {
      if (mounted) setState(() => isLoading = false);
    }
  }

  Future<void> registerWithFacebook() async {
    if (isLoading) return;
    setState(() => isLoading = true);
    try {
      final result = await FacebookAuth.instance.login(permissions: ['public_profile', 'email']);
      if (result.status == LoginStatus.cancelled) return;
      if (result.status != LoginStatus.success || result.accessToken == null) {
        throw StateError(result.message ?? 'Facebook sign-in was not completed.');
      }
     final credential = FacebookAuthProvider.credential(result.accessToken!.tokenString);
      await _clearPreviousSession();
      final signedIn = await FirebaseAuth.instance.signInWithCredential(credential);
      final user = signedIn.user;
      if (user == null) {
        throw StateError('No user returned by Firebase.');
      }
      await _completeRegistration(user);
    } on FirebaseAuthException catch (e) {
      showMessage(firebaseError(e));
    } catch (e) {
      showMessage('Facebook sign-in failed: $e');
    } finally {
      if (mounted) setState(() => isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Form(
      key: formKey,
      child: EntryPage(
        title: 'Create account',
        subtitle: 'Join TalkiePal to practice speech with your child',
        back: true,
        children: [
          EntryField(
            controller: emailController,
            hint: 'Email',
            icon: Icons.mail_outline_rounded,
            enabled: !isLoading,
            keyboardType: TextInputType.emailAddress,
            autovalidateMode: AutovalidateMode.onUserInteraction,
            validator: (value) {
              final email = value?.trim() ?? '';
              if (email.isEmpty) return 'Email is required';
              if (!RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(email)) {
                return 'Enter a valid email';
              }
              return null;
            },
          ),
          EntryField(
            controller: usernameController,
            hint: 'Username',
            icon: Icons.person_outline_rounded,
            enabled: !isLoading,
            autovalidateMode: AutovalidateMode.onUserInteraction,
            validator: (value) => (value?.trim().isEmpty ?? true) ? 'Username is required' : null,
          ),
          EntryField(
            controller: passwordController,
            hint: 'Password',
            icon: Icons.lock_outline_rounded,
            password: true,
            enabled: !isLoading,
            autovalidateMode: AutovalidateMode.onUserInteraction,
            validator: (value) {
              if (value == null || value.isEmpty) {
                return 'Password is required';
              }

              if (value.length < 8) {
                return 'Password must be at least 8 characters';
              }

              if (!RegExp(r'[A-Z]').hasMatch(value)) {
                return 'Include at least one uppercase letter';
              }

              if (!RegExp(r'[a-z]').hasMatch(value)) {
                return 'Include at least one lowercase letter';
              }

              if (!RegExp(r'[0-9]').hasMatch(value)) {
                return 'Include at least one number';
              }

              if (!RegExp(r'[!@#$%^&*(),.?":{}|<>_+=~`;/\\\[\]-]').hasMatch(value)) {
                return 'Include at least one special character';
              }

              return null;
            },
          ),
          EntryField(
            controller: rewritePasswordController,
            hint: 'Confirm password',
            icon: Icons.lock_outline_rounded,
            password: true,
            enabled: !isLoading,
            autovalidateMode: AutovalidateMode.onUserInteraction,
            validator: (value) {
              if (value == null || value.isEmpty) return 'Please re-write password';
              if (value != passwordController.text) return 'Passwords do not match';
              return null;
            },
          ),
          const SizedBox(height: 8),
          EntryButton(label: 'Create account', onPressed: register, busy: isLoading),
          const SizedBox(height: 24),
          EntrySocialButtons(
            text: 'or sign up with',
            onGoogle: isLoading ? null : registerWithGoogle,
            onFacebook: isLoading ? null : registerWithFacebook,
          ),
          const Spacer(),
          const SizedBox(height: 16),
          EntryLink(
            text: 'Already have an account? ',
            link: 'Log in',
            onTap: isLoading
                ? null
                : () => Navigator.pushReplacement(
              context,
              MaterialPageRoute(
                settings: const RouteSettings(name: 'login'),
                builder: (_) => const LoginScreen(),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
