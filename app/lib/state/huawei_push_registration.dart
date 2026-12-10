import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../remote/secret_store.dart';
import 'android_features.dart';
import 'connection_state.dart';
import 'hosts_state.dart';
import 'notify_state.dart';

const huaweiPushChannel = MethodChannel('dsh/huawei-push');

class HuaweiPushFailure implements Exception {
  const HuaweiPushFailure(this.code);
  final String code;
  @override
  String toString() => code;
}

// The registration and its click capability belong to one endpoint/account,
// including after an SSH host edit or a Remote server/account switch.
final _identity = Provider.family<String?, HostRef>((ref, host) {
  if (host.kind == HostKind.ssh) {
    final config = ref.watch(hostsProvider).sshById(host.id);
    if (config == null || config.hostKeyFingerprint == null) return null;
    return jsonEncode([host.id, config.address, config.hostKeyFingerprint, config.remotePort]);
  }
  if (host.kind == HostKind.relay) {
    final scope = ref.watch(remoteHttpsScopeProvider);
    if (scope == null || ref.watch(relayAccountProvider).asData?.value.hostById(host.id) == null) return null;
    return jsonEncode([host.id, scope.server, scope.account]);
  }
  return null;
});

class HuaweiPushBindings {
  HuaweiPushBindings(this.secrets);
  final SecretStore secrets;
  static const _key = 'huawei.push.bindings';
  Future<void> _tail = Future.value();

  // Serialize opt-in, token refresh, and revocation so an older registration
  // cannot land on the Host after a newer unregister for the same binding.
  Future<T> run<T>(Future<T> Function() work) {
    final next = _tail.then((_) => work());
    _tail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<Map<String, dynamic>> _load() async {
    final raw = await secrets.read(_key);
    return raw == null ? {} : jsonDecode(raw) as Map<String, dynamic>;
  }

  Future<bool?> desired(String identity) async => (await _load())[identity]?['enabled'] as bool?;

  Future<String?> select(String identity, HostRef host, bool enable) async {
    final bindings = await _load();
    final existing = bindings[identity];
    if (existing != null) {
      if (existing['enabled'] != enable) {
        existing['enabled'] = enable;
        await secrets.write(_key, jsonEncode(bindings));
      }
      return existing['binding'] as String;
    }
    if (!enable) return null;
    final random = Random.secure();
    final binding = base64UrlEncode(List.generate(32, (_) => random.nextInt(256))).replaceAll('=', '');
    bindings[identity] = {'host': host.encode(), 'binding': binding, 'enabled': true};
    await secrets.write(_key, jsonEncode(bindings));
    return binding;
  }

  Future<void> remove(String identity) async {
    final bindings = (await _load())..remove(identity);
    await secrets.write(_key, jsonEncode(bindings));
  }

  Future<({HostRef host, String identity})?> lookup(String binding) async {
    for (final entry in (await _load()).entries) {
      if (entry.value['enabled'] == true && entry.value['binding'] == binding) {
        final host = HostRef.decode(entry.value['host'] as String?);
        if (!host.isLocal) return (host: host, identity: entry.key);
      }
    }
    return null;
  }

  /// The phone may have lost its connection to a Host being forgotten. Revoking
  /// the device token also invalidates that Host's copy at the push service.
  /// Other opted-in Hosts obtain the replacement at their next connection.
  Future<void> forget(bool Function(HostRef host) matches) async {
    final bindings = await _load();
    var changed = false;
    for (final entry in bindings.values) {
      if (matches(HostRef.decode(entry['host'] as String?))) {
        entry['enabled'] = false;
        entry['forgotten'] = true;
        changed = true;
      }
    }
    if (changed) await secrets.write(_key, jsonEncode(bindings));
  }

  Future<void> finishRevocations() async {
    final bindings = await _load();
    if (!bindings.values.any((entry) => entry['forgotten'] == true)) return;
    await huaweiPushChannel.invokeMethod<void>('deleteToken');
    bindings.removeWhere((_, entry) => entry['forgotten'] == true);
    await secrets.write(_key, jsonEncode(bindings));
  }

  Future<void> revokeDevice() async {
    if ((await _load()).isNotEmpty) await huaweiPushChannel.invokeMethod<void>('deleteToken');
  }
}

final huaweiPushBindingsProvider = Provider((ref) => HuaweiPushBindings(ref.watch(secretStoreProvider)));

/// Retire tap authority before removing credentials. A network failure while
/// revoking the Huawei token stays pending across restart and can be retried
/// from the registration status, without preventing sign-out.
Future<void> forgetHuaweiPushHosts(Ref ref, bool Function(HostRef host) matches) async {
  if (ref.read(operatingSystemProvider) != 'ohos') return;
  final store = ref.read(huaweiPushBindingsProvider);
  await store.run(() => store.forget(matches));
  if (ref.mounted) ref.invalidate(huaweiPushRegistrationProvider);
}

final huaweiPushRegistrationProvider = AsyncNotifierProvider<HuaweiPushRegistration, bool>(HuaweiPushRegistration.new);

class HuaweiPushRegistration extends AsyncNotifier<bool> {
  @override
  Future<bool> build() async {
    if (ref.watch(operatingSystemProvider) != 'ohos') return false;
    final prefs = ref.watch(notifyPrefsProvider);
    if (!prefs.loaded) return false;
    final store = ref.watch(huaweiPushBindingsProvider);
    final revocations = store.run(store.finishRevocations);
    if (!prefs.enabled) {
      await revocations;
      await store.run(store.revokeDevice);
      return false;
    }
    final host = ref.watch(activeHostProvider);
    if (host.isLocal) {
      await revocations;
      return false;
    }
    final identity = ref.watch(_identity(host));
    final owner = ref;
    final connection = ref.watch(activeConnectionProvider).asData?.value;
    await revocations;
    return store.run(() async {
      if (identity == null) return false;
      final wanted = await store.desired(identity);
      if (wanted == null || !owner.mounted) return false;
      return _sync(owner, host, identity, connection, prefs, store, wanted);
    });
  }

  Future<void> setEnabled(bool value) async {
    final owner = ref;
    final host = ref.read(activeHostProvider);
    final identity = ref.read(_identity(host));
    final connection = ref.read(activeConnectionProvider).asData?.value;
    final prefs = ref.read(notifyPrefsProvider);
    final store = ref.read(huaweiPushBindingsProvider);
    state = const AsyncLoading();
    final next = await AsyncValue.guard(
      () => store.run(() async {
        if (identity == null || !owner.mounted) throw const HuaweiPushFailure('PUSH_HOST_UNAVAILABLE');
        return _sync(owner, host, identity, connection, prefs, store, value);
      }),
    );
    if (owner.mounted) state = next;
  }

  Future<bool> _sync(
    Ref owner,
    HostRef host,
    String identity,
    HostConnection? connection,
    NotifyPrefs prefs,
    HuaweiPushBindings store,
    bool enable,
  ) async {
    final binding = await store.select(identity, host, enable);
    if (binding == null) return false;
    if (!owner.mounted) throw const HuaweiPushFailure('PUSH_HOST_CHANGED');
    if (connection == null || connection.isLocal || connection.hostId != host.id || connection.kind != host.kind) {
      throw const HuaweiPushFailure('PUSH_HOST_UNAVAILABLE');
    }
    final carrier = connection.client.carrier;
    if (carrier is! DshHttpCarrier) throw const HuaweiPushFailure('PUSH_TRANSPORT_UNSUPPORTED');
    if (carrier.connection.cookie == null) throw const HuaweiPushFailure('PUSH_AUTH_REQUIRED');
    try {
      if (!enable) {
        await connection.client.updateHuaweiPush(binding: binding);
        await store.remove(identity);
        return false;
      }
      if (!prefs.enabled || !prefs.loaded) throw const HuaweiPushFailure('PUSH_DISABLED');
      final system = await owner.read(notifyChannelProvider).status();
      if (!system.native) throw const HuaweiPushFailure('PUSH_PERMISSION_UNKNOWN');
      if (!system.enabled) throw const HuaweiPushFailure('PUSH_PERMISSION');
      final String? token;
      try {
        token = await huaweiPushChannel.invokeMethod<String>('getToken');
      } on PlatformException catch (error) {
        if (error.code == 'PUSH_KIT_UNAVAILABLE') throw const HuaweiPushFailure('PUSH_KIT_UNAVAILABLE');
        throw const HuaweiPushFailure('PUSH_TOKEN_UNAVAILABLE');
      } on MissingPluginException {
        throw const HuaweiPushFailure('PUSH_TOKEN_UNAVAILABLE');
      }
      if (token == null || token.isEmpty) throw const HuaweiPushFailure('PUSH_TOKEN_UNAVAILABLE');
      if (!owner.mounted) throw const HuaweiPushFailure('PUSH_HOST_CHANGED');
      await connection.client.updateHuaweiPush(
        binding: binding,
        token: token,
        kinds: [
          if (prefs.done) ...['done', 'dsbot-bot', 'dsbot-room'],
          if (prefs.failed) 'failed',
          if (prefs.approval) 'approval',
          if (prefs.question) 'question',
        ],
      );
      return true;
    } on DshRemoteException catch (e) {
      throw HuaweiPushFailure(switch (e.code) {
        'PUSH_UNAVAILABLE' || 'PUSH_REFUSED' => e.code,
        _ => 'PUSH_REGISTRATION_FAILED',
      });
    } on DshTransportException {
      throw const HuaweiPushFailure('PUSH_HOST_UNAVAILABLE');
    } on HuaweiPushFailure {
      rethrow;
    } catch (_) {
      throw const HuaweiPushFailure('PUSH_REGISTRATION_FAILED');
    }
  }
}

/// A tap is strictly navigation. Resolve the unguessable Host binding first,
/// then wait for saved hosts/Remote login to finish restoring on cold launch.
Future<NotifyTap?> resolveHuaweiPushTap(WidgetRef ref, Object? raw) async {
  if (raw is! Map || raw['binding'] is! String || raw['sessionId'] is! String) return null;
  final binding = raw['binding'] as String, session = raw['sessionId'] as String;
  final kind = raw['kind'];
  if (!RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(binding) ||
      session.isEmpty ||
      session.length > 200 ||
      !const {'session', 'dsbot-bot', 'dsbot-room'}.contains(kind)) {
    return null;
  }
  final target = await ref.read(huaweiPushBindingsProvider).lookup(binding);
  if (target == null || !ref.context.mounted) return null;
  if (target.host.kind == HostKind.ssh) {
    await ref.read(hostsProvider.notifier).ready;
  } else {
    await ref.read(relayAccountProvider.future);
  }
  if (!ref.context.mounted || ref.read(_identity(target.host)) != target.identity) return null;
  return NotifyTap(host: target.host, sessionId: session, kind: kind as String);
}

/// Foreground banners remain local. In the background the Host already sent
/// the OS alert for a subscription it has acknowledged.
bool huaweiPushOwnsBackground(Ref ref, HostRef host) =>
    ref.read(operatingSystemProvider) == 'ohos' &&
    host == ref.read(activeHostProvider) &&
    ref.read(huaweiPushRegistrationProvider).asData?.value == true;
