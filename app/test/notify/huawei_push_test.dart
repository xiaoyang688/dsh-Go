import 'dart:async';

import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/huawei_push_registration.dart';
import 'package:dsh_app/state/notify_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _System extends NotifyChannel {
  _System([this.value = const NotifySystemStatus()]);
  final NotifySystemStatus value;

  @override
  Future<NotifySystemStatus> status() async => value;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('bindings survive restart, distinguish accounts, and retire clicks immediately on disable', () async {
    final storage = MemorySecretStore();
    final bindings = HuaweiPushBindings(storage);
    const host = HostRef.relay('shared-id');
    final first = (await bindings.select('account-a', host, true))!;
    final second = (await bindings.select('account-b', host, true))!;
    expect(first, hasLength(43));
    expect(first, isNot(second));
    final restored = HuaweiPushBindings(storage);
    expect(await restored.lookup(second), (host: host, identity: 'account-b'));
    expect(await restored.select('account-a', host, false), first);
    expect(await restored.lookup(first), isNull);
    expect(await restored.desired('account-a'), false);
    expect(await restored.lookup(second), isNotNull);
  });

  for (final (system, nativeError, expected) in [
    (const NotifySystemStatus(enabled: false), null, 'PUSH_PERMISSION'),
    (const NotifySystemStatus.unavailable(), null, 'PUSH_PERMISSION_UNKNOWN'),
    (const NotifySystemStatus(), 'PUSH_KIT_UNAVAILABLE', 'PUSH_KIT_UNAVAILABLE'),
    (const NotifySystemStatus(), 'private-native-detail', 'PUSH_TOKEN_UNAVAILABLE'),
  ]) {
    test('reports $expected while keeping native details private', () async {
      SharedPreferences.setMockInitialValues({});
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var calls = 0;
      messenger.setMockMethodCallHandler(huaweiPushChannel, (call) async {
        calls++;
        throw PlatformException(code: nativeError!, message: 'private-native-message');
      });
      addTearDown(() => messenger.setMockMethodCallHandler(huaweiPushChannel, null));
      final client = DshClient(
        DshConnection(
          Uri.parse('http://127.0.0.1:1'),
          cookie: const DshCookie(name: 'dsh-auth-test', value: 'fixture', authority: '127.0.0.1:1'),
        ),
      );
      final c = ProviderContainer(
        overrides: [
          operatingSystemProvider.overrideWithValue('ohos'),
          secretStoreProvider.overrideWithValue(MemorySecretStore()),
          notifyChannelProvider.overrideWithValue(_System(system)),
          activeConnectionProvider.overrideWithValue(
            AsyncData(HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'first')),
          ),
        ],
      );
      addTearDown(c.dispose);
      addTearDown(client.close);
      await c.read(notifyPrefsProvider.notifier).setEnabled(true);
      final hosts = c.read(hostsProvider.notifier);
      await hosts.ready;
      await hosts.saveSsh(
        SshHostConfig(id: 'first', name: 'first', host: 'localhost', user: 'test', hostKeyFingerprint: 'fixture'),
      );
      c.read(activeHostProvider.notifier).select(const HostRef.ssh('first'));
      await c.read(huaweiPushRegistrationProvider.future);
      await c.read(huaweiPushRegistrationProvider.notifier).setEnabled(true);
      final error = c.read(huaweiPushRegistrationProvider).error;
      expect(error, isA<HuaweiPushFailure>());
      expect(error.toString(), expected);
      expect(calls, nativeError == null ? 0 : 1);
    });
  }

  test('changing host while fetching token never registers the replacement or sets its switch', () async {
    SharedPreferences.setMockInitialValues({});
    final entered = Completer<void>(), token = Completer<String>();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(huaweiPushChannel, (call) async {
      expect(call.method, 'getToken');
      entered.complete();
      return token.future;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(huaweiPushChannel, null));
    final client = DshClient(
      DshConnection(
        Uri.parse('http://127.0.0.1:1'),
        cookie: const DshCookie(name: 'dsh-auth-test', value: 'fixture', authority: '127.0.0.1:1'),
      ),
    );
    final c = ProviderContainer(
      overrides: [
        operatingSystemProvider.overrideWithValue('ohos'),
        secretStoreProvider.overrideWithValue(MemorySecretStore()),
        notifyChannelProvider.overrideWithValue(_System()),
        activeConnectionProvider.overrideWith((ref) {
          final host = ref.watch(activeHostProvider);
          return AsyncData(HostConnection(client: client, isLocal: false, kind: host.kind, hostId: host.id));
        }),
      ],
    );
    addTearDown(c.dispose);
    addTearDown(client.close);
    await c.read(notifyPrefsProvider.notifier).setEnabled(true);
    final hosts = c.read(hostsProvider.notifier);
    await hosts.ready;
    for (final id in ['first', 'second']) {
      await hosts.saveSsh(SshHostConfig(id: id, name: id, host: id, user: 'test', hostKeyFingerprint: 'fixture'));
    }
    c.read(activeHostProvider.notifier).select(const HostRef.ssh('first'));
    expect(await c.read(huaweiPushRegistrationProvider.future), false);
    final pending = c.read(huaweiPushRegistrationProvider.notifier).setEnabled(true);
    await entered.future;
    c.read(activeHostProvider.notifier).select(const HostRef.ssh('second'));
    final next = c.read(huaweiPushRegistrationProvider.future);
    token.complete('fixture');
    await pending;
    expect(await next, false);
    expect(c.read(huaweiPushRegistrationProvider).requireValue, false);
  });
}
