"""Настраивает сгенерированные папки android/ и ios/ после `flutter create` (запускается в CI)."""
import os, re, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
os.chdir(ROOT)

def edit(path, fn):
    s = open(path, encoding='utf-8').read()
    n = fn(s)
    if n != s:
        open(path, 'w', encoding='utf-8').write(n)
        print('patched', path)

# --- Android: разрешения и название ---
PERMS = ['FOREGROUND_SERVICE', 'FOREGROUND_SERVICE_REMOTE_MESSAGING', 'FOREGROUND_SERVICE_MICROPHONE', 'USE_FULL_SCREEN_INTENT', 'RECEIVE_BOOT_COMPLETED', 'VIBRATE', 'REQUEST_IGNORE_BATTERY_OPTIMIZATIONS', 'REQUEST_INSTALL_PACKAGES', 'INTERNET', 'RECORD_AUDIO', 'CAMERA', 'POST_NOTIFICATIONS', 'MODIFY_AUDIO_SETTINGS', 'ACCESS_NETWORK_STATE', 'CHANGE_NETWORK_STATE', 'WAKE_LOCK', 'BLUETOOTH_CONNECT', 'READ_MEDIA_IMAGES', 'READ_MEDIA_VIDEO', 'READ_MEDIA_VISUAL_USER_SELECTED', 'READ_EXTERNAL_STORAGE']
SHARE = '''            <!-- «Поделиться» из других приложений: фото, видео, файлы, ссылки (ShareIn.kt) -->
            <intent-filter>
                <action android:name="android.intent.action.SEND"/>
                <category android:name="android.intent.category.DEFAULT"/>
                <data android:mimeType="*/*"/>
            </intent-filter>
            <intent-filter>
                <action android:name="android.intent.action.SEND_MULTIPLE"/>
                <category android:name="android.intent.category.DEFAULT"/>
                <data android:mimeType="*/*"/>
            </intent-filter>
'''
def manifest(s):
    if 'android.intent.action.SEND"' not in s:
        i = s.find('</activity>', s.index('android:name=".MainActivity"'))
        if i < 0:
            raise SystemExit('не найдено окно MainActivity — «Поделиться» не добавлено')
        i = s.rindex('\n', 0, i) + 1
        s = s[:i] + SHARE + s[i:]
    for p in PERMS:
        line = f'<uses-permission android:name="android.permission.{p}"/>'
        if line not in s:
            s = s.replace('<application', line + '\n    <application', 1)
    s = re.sub(r'android:label="[^"]*"', 'android:label="Ласточка"', s)
    # приложение и окно: движок живёт после закрытия окна, звонок показывается поверх блокировки
    # данные Ласточки не попадают в резервные копии Android (облако, adb backup)
    if 'android:allowBackup' not in s:
        s = s.replace('<application', '<application\n        android:allowBackup="false"\n        android:fullBackupContent="false"\n        android:dataExtractionRules="@xml/data_extraction_rules"', 1)
    if 'android:name=".MainApplication"' not in s:
        if 'android:name="${applicationName}"' in s:
            s = s.replace('android:name="${applicationName}"', 'android:name=".MainApplication"', 1)
        else:
            s = s.replace('<application', '<application\n        android:name=".MainApplication"', 1)
    comps = '''
        <service android:name=".SyncService" android:exported="false" android:foregroundServiceType="remoteMessaging|microphone"/>
        <receiver android:name=".BootReceiver" android:exported="true">
            <intent-filter>
                <action android:name="android.intent.action.BOOT_COMPLETED"/>
                <action android:name="android.intent.action.MY_PACKAGE_REPLACED"/>
            </intent-filter>
        </receiver>
        <receiver android:exported="false" android:name="com.dexterous.flutterlocalnotifications.ActionBroadcastReceiver"/>
        <!-- напоминания о сообщениях: уведомление по расписанию, в том числе после перезагрузки телефона -->
        <receiver android:exported="false" android:name="com.dexterous.flutterlocalnotifications.ScheduledNotificationReceiver"/>
        <receiver android:exported="false" android:name="com.dexterous.flutterlocalnotifications.ScheduledNotificationBootReceiver">
            <intent-filter>
                <action android:name="android.intent.action.BOOT_COMPLETED"/>
                <action android:name="android.intent.action.MY_PACKAGE_REPLACED"/>
                <action android:name="android.intent.action.QUICKBOOT_POWERON"/>
                <action android:name="com.htc.intent.action.QUICKBOOT_POWERON"/>
            </intent-filter>
        </receiver>
        <receiver android:exported="false" android:name=".InstallStatusReceiver"/>
        <receiver android:exported="false" android:name=".CallActionReceiver"/>
        <activity android:name=".CallLockActivity" android:exported="false"
            android:showWhenLocked="true" android:turnScreenOn="true"
            android:excludeFromRecents="true" android:taskAffinity="app.lastochka.call"
            android:launchMode="singleTop" android:theme="@android:style/Theme.Material.NoActionBar"/>
'''
    if '.SyncService' not in s:
        s = s.replace('</application>', comps + '    </application>', 1)
    # окно Ласточки — всегда одно: уведомление о звонке, нажатие на сообщение, обновление открывают
    # уже существующее окно (onNewIntent), а не второе. Два окна на один движок Flutter роняли
    # приложение после звонка («FlutterEngine … attached to by another activity»)
    s, n = re.subn(r'android:launchMode="[^"]*"', 'android:launchMode="singleTask"', s, count=1)
    if n == 0:
        s = s.replace('android:name=".MainActivity"', 'android:name=".MainActivity"\n            android:launchMode="singleTask"', 1)
    if 'android:launchMode="singleTask"' not in s:
        raise SystemExit('не удалось задать launchMode="singleTask" для окна Ласточки')
    return s
edit('android/app/src/main/AndroidManifest.xml', manifest)

import shutil, glob
kt_dir = 'android/app/src/main/kotlin/app/lastochka/lastochka'
if os.path.isdir('android'):
    os.makedirs(kt_dir, exist_ok=True)
    for f in glob.glob('tool/android/*.kt'):
        shutil.copy(f, kt_dir)
    os.makedirs('android/app/src/main/res/drawable', exist_ok=True)
    shutil.copy('tool/android/ic_notification.xml', 'android/app/src/main/res/drawable/ic_notification.xml')

gradle = 'android/app/build.gradle.kts'
# в CI APK подписывается отдельным этапом (android-sign); здесь — только если ключ положили для локальной сборки
signed = os.path.exists('android/key.properties')
def gradle_fn(s):
    s = s.replace('minSdk = flutter.minSdkVersion', 'minSdk = 23')
    # уведомлениям нужна поддержка новых функций Java на старых Android
    if 'isCoreLibraryDesugaringEnabled' not in s:
        s = s.replace('compileOptions {', 'compileOptions {\n        isCoreLibraryDesugaringEnabled = true', 1)
        s += '\ndependencies {\n    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")\n    implementation("androidx.appcompat:appcompat:1.7.0")\n    // та же версия Media3, что у модуля video_player — иначе части библиотеки не сойдутся\n    implementation("androidx.media3:media3-transformer:1.9.2")\n    implementation("androidx.media3:media3-effect:1.9.2")\n    implementation("androidx.media3:media3-common:1.9.2")\n}\n'
    s = re.sub(r'ndkVersion = .*', 'ndkVersion = "27.0.12077973"', s)
    # сборка под один тип процессора (--target-platform) — и библиотеки плагинов (звонки, сканер QR)
    # кладём только для него, иначе в APK попадают все три набора
    if 'abiFilters' not in s:
        assert '    defaultConfig {' in s, 'defaultConfig не найден'
        s = s.replace('    defaultConfig {', """    defaultConfig {
        val abi = System.getenv("LASTOCHKA_ABI")
        if (!abi.isNullOrEmpty()) ndk { abiFilters.clear(); abiFilters.add(abi) }""", 1)
        # Flutter сам добавляет все типы процессоров — лишние библиотеки вырезаем при упаковке
        s = s.replace('\nandroid {', """
android {
    System.getenv("LASTOCHKA_ABI")?.takeIf { it.isNotEmpty() }?.let { keep ->
        packaging { jniLibs { excludes += listOf("arm64-v8a", "armeabi-v7a", "x86_64", "x86").filter { it != keep }.map { "lib/$it/**" } } }
    }""", 1)
    if signed and 'create("release")' not in s:
        block = '''    signingConfigs {
        create("release") {
            storeFile = file(keystoreProperties["storeFile"] as String)
            storePassword = keystoreProperties["storePassword"] as String
            keyAlias = keystoreProperties["keyAlias"] as String
            keyPassword = keystoreProperties["keyPassword"] as String
        }
    }

    buildTypes {'''
        s = s.replace('    buildTypes {', block, 1)
        header = 'import java.io.FileInputStream\nimport java.util.Properties\n\n'
        props = '\nval keystoreProperties = Properties().apply { load(FileInputStream(rootProject.file("key.properties"))) }\n\nandroid {'
        s = header + s.replace('\nandroid {', props, 1)
        s = s.replace('signingConfig = signingConfigs.getByName("debug")', 'signingConfig = signingConfigs.getByName("release")')
        # шаблон Flutter поменялся и подстановка не сработала — лучше остановить сборку, чем выпустить APK с временной подписью
        assert 'signingConfigs.getByName("release")' in s, 'ci_prepare: подпись release не подставлена в build.gradle.kts'
    return s
edit(gradle, gradle_fn)
print('android signing:', 'release key' if signed else 'DEBUG key (секрет ANDROID_KEYSTORE не задан)')

# правила сжатия кода: модуль звонков WebRTC вызывается из нативного кода
with open('android/app/proguard-rules.pro', 'a', encoding='utf-8') as f:
    f.write('-keep class org.webrtc.** { *; }\n-keep class com.cloudwebrtc.webrtc.** { *; }\n')

# --- iOS и macOS: название и описания доступа ---
USAGE = {
    'NSCameraUsageDescription': 'Камера нужна для видеозвонков и фото',
    'NSMicrophoneUsageDescription': 'Микрофон нужен для звонков и голосовых сообщений',
    'NSPhotoLibraryUsageDescription': 'Доступ к фото нужен, чтобы отправлять снимки в чат',
    'NSPhotoLibraryAddUsageDescription': 'Ласточка сохраняет фото и видео из чатов в вашу галерею',
    'NSSpeechRecognitionUsageDescription': 'Нужно, чтобы превращать голосовые сообщения в текст. Распознавание идёт на устройстве, запись никуда не отправляется',
    'NSFaceIDUsageDescription': 'Face ID нужен, чтобы разблокировать Ласточку без код-пароля',
}
def plist_fn(s):
    if '<key>CFBundleDisplayName</key>' in s:
        s = re.sub(r'(<key>CFBundleDisplayName</key>\s*<string>)[^<]*', r'\1Ласточка', s)
    else:
        USAGE['CFBundleDisplayName'] = 'Ласточка'
    add = ''.join(f'\t<key>{k}</key>\n\t<string>{v}</string>\n' for k, v in USAGE.items() if f'<key>{k}</key>' not in s)
    USAGE.pop('CFBundleDisplayName', None)
    i = s.rindex('</dict>')
    return s[:i] + add + s[i:]
for plist in ('ios/Runner/Info.plist', 'macos/Runner/Info.plist'):
    if os.path.exists(plist):
        edit(plist, plist_fn)
# --- iOS: уведомления Apple (APNs) — право aps-environment ---
# В файле — development; при выгрузке в App Store Xcode сам ставит production по профилю распространения.
if os.path.exists('ios/Runner.xcodeproj/project.pbxproj'):
    if not os.path.exists('ios/Runner/Runner.entitlements'):
        open('ios/Runner/Runner.entitlements', 'w', encoding='utf-8').write(
            '<?xml version="1.0" encoding="UTF-8"?>\n'
            '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
            '<plist version="1.0">\n<dict>\n\t<key>aps-environment</key>\n\t<string>development</string>\n</dict>\n</plist>\n')
        print('created ios/Runner/Runner.entitlements')
    def ios_ent_fn(s):
        if 'CODE_SIGN_ENTITLEMENTS = Runner/Runner.entitlements' in s:
            return s
        # только у самого приложения (не у RunnerTests)
        return re.sub(r'(\n(\s*))(PRODUCT_BUNDLE_IDENTIFIER = [\w.]+;)(?=\n)',
                      lambda m: m.group(0) if m.group(3).endswith('.RunnerTests;')
                      else f'{m.group(1)}CODE_SIGN_ENTITLEMENTS = Runner/Runner.entitlements;{m.group(1)}{m.group(3)}', s)
    edit('ios/Runner.xcodeproj/project.pbxproj', ios_ent_fn)
    # Только iPhone: иначе App Store требует снимки и проверку на iPad (на iPad запускается версия для iPhone)
    edit('ios/Runner.xcodeproj/project.pbxproj',
         lambda s: s.replace('TARGETED_DEVICE_FAMILY = "1,2";', 'TARGETED_DEVICE_FAMILY = 1;'))

# --- iOS: «Поделиться → Ласточка» — расширение ShareExtension (файлы — в tool/ios/ShareExtension) ---
# Расширение и Ласточка обмениваются файлами через общую папку (App Group) — право нужно обоим.
APP_GROUP = 'group.app.lastochka.lastochka'
def group_fn(s):
    if APP_GROUP in s:
        return s
    i = s.rindex('</dict>')
    return s[:i] + f'\t<key>com.apple.security.application-groups</key>\n\t<array>\n\t\t<string>{APP_GROUP}</string>\n\t</array>\n' + s[i:]
def scheme_fn(s):  # расширение открывает Ласточку по этому адресу
    if 'lastochka-share' in s:
        return s
    i = s.rindex('</dict>')
    return s[:i] + ('\t<key>CFBundleURLTypes</key>\n\t<array>\n\t\t<dict>\n\t\t\t<key>CFBundleURLName</key>\n\t\t\t<string>app.lastochka.share</string>\n'
                    '\t\t\t<key>CFBundleURLSchemes</key>\n\t\t\t<array>\n\t\t\t\t<string>lastochka-share</string>\n\t\t\t</array>\n\t\t</dict>\n\t</array>\n') + s[i:]
def share_target_fn(s):
    if '/* ShareExtension */' in s:
        return s
    m = re.search(r'PRODUCT_BUNDLE_IDENTIFIER = ([\w.]+);', s[s.index('CODE_SIGN_ENTITLEMENTS = Runner/Runner.entitlements;'):])
    app_id = m.group(1)
    team = re.search(r'DEVELOPMENT_TEAM = (\w+);', s)
    ids = {k: f'5AEE0001000000000000{i:04X}' for i, k in enumerate(
        ['target', 'product', 'swift', 'plist', 'ent', 'group', 'src', 'fw', 'res', 'bswift', 'bappex', 'embed',
         'proxy', 'dep', 'list', 'Debug', 'Release', 'Profile'])}
    base = re.search(r'(\w{24}) /\* Generated\.xcconfig \*/', s).group(1)
    def ins(s, mark, text, before=True):
        if s.count(mark) != 1:
            raise SystemExit(f'project.pbxproj: шаблон изменился ({mark.strip()}), расширение «Поделиться» не добавлено')
        return s.replace(mark, text + mark if before else mark + text)
    s = ins(s, '/* End PBXBuildFile section */', f'''\t\t{ids['bswift']} /* ShareViewController.swift in Sources */ = {{isa = PBXBuildFile; fileRef = {ids['swift']} /* ShareViewController.swift */; }};
\t\t{ids['bappex']} /* ShareExtension.appex in Embed Foundation Extensions */ = {{isa = PBXBuildFile; fileRef = {ids['product']} /* ShareExtension.appex */; settings = {{ATTRIBUTES = (RemoveHeadersOnCopy, ); }}; }};
''')
    s = ins(s, '/* End PBXFileReference section */', f'''\t\t{ids['product']} /* ShareExtension.appex */ = {{isa = PBXFileReference; explicitFileType = "wrapper.app-extension"; includeInIndex = 0; path = ShareExtension.appex; sourceTree = BUILT_PRODUCTS_DIR; }};
\t\t{ids['swift']} /* ShareViewController.swift */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = ShareViewController.swift; sourceTree = "<group>"; }};
\t\t{ids['plist']} /* Info.plist */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = "<group>"; }};
\t\t{ids['ent']} /* ShareExtension.entitlements */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.entitlements; path = ShareExtension.entitlements; sourceTree = "<group>"; }};
''')
    s = ins(s, '/* End PBXContainerItemProxy section */', f'''\t\t{ids['proxy']} /* PBXContainerItemProxy */ = {{
\t\t\tisa = PBXContainerItemProxy;
\t\t\tcontainerPortal = 97C146E61CF9000F007C117D /* Project object */;
\t\t\tproxyType = 1;
\t\t\tremoteGlobalIDString = {ids['target']};
\t\t\tremoteInfo = ShareExtension;
\t\t}};
''')
    s = ins(s, '/* End PBXTargetDependency section */', f'''\t\t{ids['dep']} /* PBXTargetDependency */ = {{
\t\t\tisa = PBXTargetDependency;
\t\t\ttarget = {ids['target']} /* ShareExtension */;
\t\t\ttargetProxy = {ids['proxy']} /* PBXContainerItemProxy */;
\t\t}};
''')
    s = ins(s, '/* End PBXCopyFilesBuildPhase section */', f'''\t\t{ids['embed']} /* Embed Foundation Extensions */ = {{
\t\t\tisa = PBXCopyFilesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tdstPath = "";
\t\t\tdstSubfolderSpec = 13;
\t\t\tfiles = (
\t\t\t\t{ids['bappex']} /* ShareExtension.appex in Embed Foundation Extensions */,
\t\t\t);
\t\t\tname = "Embed Foundation Extensions";
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
''')
    for kind, key, name, files in (('Sources', 'src', 'Sources', f"\t\t\t\t{ids['bswift']} /* ShareViewController.swift in Sources */,\n"),
                                   ('Frameworks', 'fw', 'Frameworks', ''), ('Resources', 'res', 'Resources', '')):
        s = ins(s, f'/* End PBX{kind}BuildPhase section */', f'''\t\t{ids[key]} /* {name} */ = {{
\t\t\tisa = PBX{kind}BuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
{files}\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
''')
    s = ins(s, '/* End PBXGroup section */', f'''\t\t{ids['group']} /* ShareExtension */ = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
\t\t\t\t{ids['swift']} /* ShareViewController.swift */,
\t\t\t\t{ids['plist']} /* Info.plist */,
\t\t\t\t{ids['ent']} /* ShareExtension.entitlements */,
\t\t\t);
\t\t\tpath = ShareExtension;
\t\t\tsourceTree = "<group>";
\t\t}};
''')
    s = ins(s, '\t\t\t\t97C146EF1CF9000F007C117D /* Products */,\n', f"\t\t\t\t{ids['group']} /* ShareExtension */,\n")
    s = ins(s, '\t\t\t\t97C146EE1CF9000F007C117D /* Runner.app */,\n', f"\t\t\t\t{ids['product']} /* ShareExtension.appex */,\n", before=False)
    s = ins(s, '/* End PBXNativeTarget section */', f'''\t\t{ids['target']} /* ShareExtension */ = {{
\t\t\tisa = PBXNativeTarget;
\t\t\tbuildConfigurationList = {ids['list']} /* Build configuration list for PBXNativeTarget "ShareExtension" */;
\t\t\tbuildPhases = (
\t\t\t\t{ids['src']} /* Sources */,
\t\t\t\t{ids['fw']} /* Frameworks */,
\t\t\t\t{ids['res']} /* Resources */,
\t\t\t);
\t\t\tbuildRules = (
\t\t\t);
\t\t\tdependencies = (
\t\t\t);
\t\t\tname = ShareExtension;
\t\t\tproductName = ShareExtension;
\t\t\tproductReference = {ids['product']} /* ShareExtension.appex */;
\t\t\tproductType = "com.apple.product-type.app-extension";
\t\t}};
''')
    # встроить — до «Thin Binary»: иначе Xcode находит замкнутый круг в порядке сборки
    s = ins(s, '\t\t\t\t3B06AD1E1E4923F5004D2608 /* Thin Binary */,\n', f"\t\t\t\t{ids['embed']} /* Embed Foundation Extensions */,\n")
    s, n = re.subn(r'(97C146ED1CF9000F007C117D /\* Runner \*/ = \{\n.*?dependencies = \(\n)', lambda m: m.group(1) + f"\t\t\t\t{ids['dep']} /* PBXTargetDependency */,\n", s, count=1, flags=re.S)
    if n != 1:
        raise SystemExit('project.pbxproj: не найдена цель Runner')
    s, n = re.subn(r'(targets = \(\n\t\t\t\t97C146ED1CF9000F007C117D /\* Runner \*/,\n)', lambda m: m.group(1) + f"\t\t\t\t{ids['target']} /* ShareExtension */,\n", s, count=1)
    if n != 1:
        raise SystemExit('project.pbxproj: не найден список целей')
    confs = ''
    for c in ('Debug', 'Release', 'Profile'):
        st = {
            'APPLICATION_EXTENSION_API_ONLY': 'YES',
            'CODE_SIGN_ENTITLEMENTS': 'ShareExtension/ShareExtension.entitlements', 'CODE_SIGN_STYLE': 'Automatic',
            'CURRENT_PROJECT_VERSION': '"$(FLUTTER_BUILD_NUMBER)"', 'ENABLE_BITCODE': 'NO',
            'GENERATE_INFOPLIST_FILE': 'NO', 'INFOPLIST_FILE': 'ShareExtension/Info.plist',
            'LD_RUNPATH_SEARCH_PATHS': '"$(inherited) @executable_path/Frameworks @executable_path/../../Frameworks"',
            'MARKETING_VERSION': '"$(FLUTTER_BUILD_NAME)"', 'PRODUCT_BUNDLE_IDENTIFIER': app_id + '.share',
            'PRODUCT_NAME': '"$(TARGET_NAME)"', 'SKIP_INSTALL': 'YES', 'SWIFT_VERSION': '5.0', 'TARGETED_DEVICE_FAMILY': '1',
        }
        if team:
            st['DEVELOPMENT_TEAM'] = team.group(1)
        if c == 'Debug':
            st['SWIFT_OPTIMIZATION_LEVEL'] = '"-Onone"'
        body = ''.join(f'\t\t\t\t{k} = {v};\n' for k, v in sorted(st.items()))
        confs += f'''\t\t{ids[c]} /* {c} */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbaseConfigurationReference = {base} /* Generated.xcconfig */;
\t\t\tbuildSettings = {{
{body}\t\t\t}};
\t\t\tname = {c};
\t\t}};
'''
    s = ins(s, '/* End XCBuildConfiguration section */', confs)
    lines = ''.join(f"\t\t\t\t{ids[c]} /* {c} */,\n" for c in ('Debug', 'Release', 'Profile'))
    return ins(s, '/* End XCConfigurationList section */', f'''\t\t{ids['list']} /* Build configuration list for PBXNativeTarget "ShareExtension" */ = {{
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
{lines}\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t}};
''')
if os.path.exists('ios/Runner.xcodeproj/project.pbxproj'):
    shutil.copytree('tool/ios/ShareExtension', 'ios/ShareExtension', dirs_exist_ok=True)
    edit('ios/Runner/Runner.entitlements', group_fn)
    edit('ios/Runner/Info.plist', scheme_fn)
    # адрес только открывает Ласточку: без этого Flutter принял бы его за название экрана и искал такой экран
    edit('ios/Runner/Info.plist', lambda s: s if 'FlutterDeepLinkingEnabled' in s else
         s[:s.rindex('</dict>')] + '\t<key>FlutterDeepLinkingEnabled</key>\n\t<false/>\n' + s[s.rindex('</dict>'):])
    edit('ios/Runner.xcodeproj/project.pbxproj', share_target_fn)

# --- iOS: звонки в фоне и входящие через CallKit ---
# voip — VoIP-уведомления (PushKit) будят Ласточку по входящему звонку; audio — разговор не прерывается,
# когда Ласточку сворачивают или блокируют телефон.
def bg_fn(s):
    if '<key>UIBackgroundModes</key>' in s:
        return s
    i = s.rindex('</dict>')
    return s[:i] + '\t<key>UIBackgroundModes</key>\n\t<array>\n\t\t<string>audio</string>\n\t\t<string>voip</string>\n\t</array>\n' + s[i:]
if os.path.exists('ios/Runner/Info.plist'):
    edit('ios/Runner/Info.plist', bg_fn)
# Плагины регистрируются сразу при запуске приложения (а не когда появится окно): по входящему звонку iOS
# запускает Ласточку в фоне без окна, и Dart должен заработать, чтобы ответ с экрана блокировки соединил звонок.
# Flutter в этом случае запускает движок без окна, а окно потом подхватывает тот же движок.
IOS_APP_DELEGATE = '''import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Создано tool/ci_prepare.py: плагины (и Dart) — сразу, в том числе при запуске в фоне по звонку
    GeneratedPluginRegistrant.register(with: self)
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}
'''
if os.path.exists('ios/Runner/AppDelegate.swift'):
    edit('ios/Runner/AppDelegate.swift', lambda s: IOS_APP_DELEGATE)

# macOS: все файлы, которые создаёт Ласточка (вложения из чатов), получают карантин Gatekeeper
if os.path.exists('macos/Runner/Info.plist'):
    def quarantine_fn(s):
        if 'LSFileQuarantineEnabled' in s:
            return s
        i = s.rindex('</dict>')
        return s[:i] + '\t<key>LSFileQuarantineEnabled</key>\n\t<true/>\n' + s[i:]
    edit('macos/Runner/Info.plist', quarantine_fn)

# --- macOS: разрешения песочницы (сеть, камера, микрофон, выбор файлов) ---
ENT = ['com.apple.security.network.client', 'com.apple.security.network.server', 'com.apple.security.device.camera',
       'com.apple.security.device.audio-input', 'com.apple.security.files.user-selected.read-write', 'com.apple.security.files.downloads.read-write']
def ent_fn(s):
    add = ''.join(f'\t<key>{k}</key>\n\t<true/>\n' for k in ENT if f'<key>{k}</key>' not in s)
    i = s.rindex('</dict>')
    return s[:i] + add + s[i:]
for e in ('macos/Runner/DebugProfile.entitlements', 'macos/Runner/Release.entitlements'):
    if os.path.exists(e):
        edit(e, ent_fn)
if os.path.exists('macos/Runner/Configs/AppInfo.xcconfig'):
    edit('macos/Runner/Configs/AppInfo.xcconfig', lambda s: re.sub(r'PRODUCT_NAME = .*', 'PRODUCT_NAME = Lastochka', s))

# --- Windows: имя программы и заголовок окна ---
if os.path.exists('windows/CMakeLists.txt'):
    edit('windows/CMakeLists.txt', lambda s: s.replace('set(BINARY_NAME "lastochka")', 'set(BINARY_NAME "Lastochka")'))
    # модуль Windows Hello (local_auth) использует старые заголовки сопрограмм — новый компилятор их отвергает
    edit('windows/CMakeLists.txt', lambda s: s if '_SILENCE_EXPERIMENTAL_COROUTINE' in s else re.sub(r'(project\([^)]*\)\n)', r'\1add_compile_definitions(_SILENCE_EXPERIMENTAL_COROUTINE_DEPRECATION_WARNINGS)\n', s, count=1))
    edit('windows/runner/main.cpp', lambda s: s.replace('L"lastochka"', 'L"\\u041b\\u0430\\u0441\\u0442\\u043e\\u0447\\u043a\\u0430"'))
    def rc(s):
        for k in ('CompanyName', 'FileDescription', 'ProductName', 'InternalName'):
            s = re.sub(r'(VALUE "%s", )"[^"]*"' % k, r'\1"Lastochka"', s)
        return re.sub(r'(VALUE "LegalCopyright", )"[^"]*"', r'\1""', s)
    edit('windows/runner/Runner.rc', rc)

# --- macOS: закрытие окна не завершает Ласточку, клик по значку в Dock снова открывает окно ---
ad = 'macos/Runner/AppDelegate.swift'
if os.path.exists(ad):
    def ad_fn(s):
        s = re.sub(r'(applicationShouldTerminateAfterLastWindowClosed\(_ sender: NSApplication\) -> Bool \{\s*return )true', r'\1false', s)
        if 'applicationShouldHandleReopen' not in s:
            i = s.rindex('}')
            s = s[:i] + """
  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag { for window in sender.windows { window.makeKeyAndOrderFront(self) } }
    NSApp.activate(ignoringOtherApps: true)
    return true
  }
""" + s[i:]
        return s
    edit(ad, ad_fn)

# --- Windows: одна копия Ласточки на пользователя (повторный запуск показывает окно из трея) ---
mc = 'windows/runner/main.cpp'
if os.path.exists(mc):
    def mc_fn(s):
        if 'LastochkaSingleInstance' in s:
            return s
        m = re.search(r'(wWinMain\([^)]*\)\s*\{)', s)
        title = 'L"\\u041b\\u0430\\u0441\\u0442\\u043e\\u0447\\u043a\\u0430"'
        code = f"""
  HANDLE single = CreateMutexW(nullptr, TRUE, L"LastochkaSingleInstance");
  // перезапуск после переподключения к RDP: ждём, пока прежняя копия завершится (до 10 с)
  if (wcsstr(GetCommandLineW(), L"--restart") != nullptr) {{
    for (int i = 0; i < 50 && single != nullptr && GetLastError() == ERROR_ALREADY_EXISTS; i++) {{
      CloseHandle(single);
      Sleep(200);
      single = CreateMutexW(nullptr, TRUE, L"LastochkaSingleInstance");
    }}
  }}
  if (single != nullptr && GetLastError() == ERROR_ALREADY_EXISTS) {{
    HWND w = FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", {title});
    if (w) {{ ShowWindow(w, SW_SHOW); ShowWindow(w, SW_RESTORE); SetForegroundWindow(w); }}
    return EXIT_SUCCESS;
  }}
"""
        return s[:m.end()] + code + s[m.end():]
    edit(mc, mc_fn)

# --- Windows: запись падений на уровне системы. Ошибку внутри видеомодуля, mpv или графики Ласточка сама не видит —
# процесс просто закрывается. Обработчик пишет в %TEMP%\lastochka_native_crash.txt код ошибки и модуль, в котором
# она случилась; при следующем запуске это попадает в отчёт («Настройки → отправить отчёт»).
if os.path.exists(mc):
    def crash_fn(s):
        if 'LastochkaCrash' in s:
            return s
        inc = '#include "utils.h"\n'
        if inc not in s:
            raise SystemExit('main.cpp: шаблон изменился, запись падений не добавлена')
        s = s.replace(inc, inc + r'''
#include <cstdio>
#include <cwchar>

// Unhandled native crash -> one line in %TEMP%\lastochka_native_crash.txt (code, module, offset).
static LONG WINAPI LastochkaCrash(EXCEPTION_POINTERS* ep) {
  wchar_t path[MAX_PATH];
  const DWORD n = GetTempPathW(MAX_PATH, path);
  if (n == 0 || n > MAX_PATH - 40) return EXCEPTION_CONTINUE_SEARCH;
  wcscat_s(path, MAX_PATH, L"lastochka_native_crash.txt");
  FILE* f = nullptr;
  if (_wfopen_s(&f, path, L"a") != 0 || f == nullptr) return EXCEPTION_CONTINUE_SEARCH;
  void* addr = ep->ExceptionRecord->ExceptionAddress;
  HMODULE mod = nullptr;
  wchar_t name[MAX_PATH] = L"?";
  if (GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                         static_cast<LPCWSTR>(addr), &mod) && mod != nullptr) {
    GetModuleFileNameW(mod, name, MAX_PATH);
  }
  const wchar_t* base = wcsrchr(name, L'\\');
  base = base ? base + 1 : name;
  SYSTEMTIME t;
  GetLocalTime(&t);
  fwprintf(f, L"%04u-%02u-%02u %02u:%02u:%02u code=0x%08lX module=%ls offset=0x%llX\n",
           t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond,
           static_cast<unsigned long>(ep->ExceptionRecord->ExceptionCode), base,
           static_cast<unsigned long long>(reinterpret_cast<const char*>(addr) - reinterpret_cast<const char*>(mod)));
  fclose(f);
  return EXCEPTION_CONTINUE_SEARCH;
}
''', 1)
        m = re.search(r'(wWinMain\([^)]*\)\s*\{)', s)
        return s[:m.end()] + '\n  SetUnhandledExceptionFilter(LastochkaCrash);' + s[m.end():]
    edit(mc, crash_fn)

# --- Windows: при автозапуске (--hidden) окно не показывается — Ласточка стартует в трее ---
fw = 'windows/runner/flutter_window.cpp'
if os.path.exists(fw):
    edit(fw, lambda s: s.replace('this->Show();', 'if (wcsstr(GetCommandLineW(), L"--hidden") == nullptr) this->Show();') if '--hidden' not in s else s)

# --- Windows: переподключение к RDP-сеансу. При отключении сеанса Windows сбрасывает графику окна, и Flutter
# её не восстанавливает — после переподключения окно белое и не отвечает. Ласточка ловит переподключение
# и через 1,5 с тихо перезапускается в том же виде (окно или трей); вход и переписка сохраняются.
if os.path.exists(fw):
    def rdp_fn(s):
        if 'WM_WTSSESSION_CHANGE' in s:
            return s
        head = '#include "flutter_window.h"\n'
        if head not in s or 'SetChildContent(' not in s or '  switch (message) {\n' not in s:
            raise SystemExit('flutter_window.cpp: шаблон изменился, обработчик переподключения RDP не добавлен')
        s = s.replace(head, head + '''
#include <shellapi.h>
#include <shobjidl.h>
#include <wtsapi32.h>
#include <cstdio>
#include <cwchar>
#include <string>
#pragma comment(lib, "Wtsapi32.lib")
#pragma comment(lib, "Shell32.lib")
#pragma comment(lib, "Ole32.lib")

namespace {
constexpr UINT_PTR kLastochkaReconnectTimer = 0x4C41;
constexpr UINT_PTR kLastochkaKickTimer = 0x4C42;
constexpr UINT_PTR kLastochkaRedrawTimer = 0x4C43;
bool g_lastochka_reconnected = false;
int g_lastochka_tries = 0;
bool g_lastochka_minimized = false;
int g_lastochka_redraws_left = 0;
ULONGLONG g_lastochka_last_kick = 0;

// Unread counter on the taskbar button (like Telegram): Dart draws %TEMP%\\lastochka_badge.ico and posts
// kLastochkaBadgeMsg (wparam = count, lparam = 1 to flash the button if the window is not in front).
const UINT kLastochkaBadgeMsg = WM_APP + 0x0B42;
void LastochkaSetBadge(HWND hwnd, int count, bool flash) {
  static ITaskbarList3* tb = nullptr;
  static HICON shown = nullptr;
  if (tb == nullptr) {
    if (FAILED(CoCreateInstance(CLSID_TaskbarList, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&tb)))) {
      tb = nullptr;
      return;
    }
    if (FAILED(tb->HrInit())) {
      tb->Release();
      tb = nullptr;
      return;
    }
  }
  HICON next = nullptr;
  if (count > 0) {
    wchar_t path[MAX_PATH];
    const DWORD n = GetTempPathW(MAX_PATH, path);
    if (n > 0 && n < MAX_PATH - 32) {
      wcscat_s(path, MAX_PATH, L"lastochka_badge.ico");
      next = static_cast<HICON>(LoadImageW(nullptr, path, IMAGE_ICON, GetSystemMetrics(SM_CXSMICON),
                                           GetSystemMetrics(SM_CYSMICON), LR_LOADFROMFILE));
    }
  }
  tb->SetOverlayIcon(hwnd, next, count > 0 ? L"Unread messages" : L"");
  if (shown != nullptr) DestroyIcon(shown);
  shown = next;
  if (flash && GetForegroundWindow() != hwnd) {
    FLASHWINFO fi{};
    fi.cbSize = sizeof(fi);
    fi.hwnd = hwnd;
    fi.dwFlags = FLASHW_TRAY | FLASHW_TIMERNOFG;
    FlashWindowEx(&fi);
  }
}

// Diagnostics: what happened to the window around RDP reconnects -> %TEMP%\\lastochka_rdp.txt (shown in the
// diagnostics report). Kept small: over 64 KB the file starts again.
void LastochkaLog(const wchar_t* what, long long a = -1, long long b = -1) {
  wchar_t path[MAX_PATH];
  const DWORD n = GetTempPathW(MAX_PATH, path);
  if (n == 0 || n > MAX_PATH - 32) return;
  wcscat_s(path, MAX_PATH, L"lastochka_rdp.txt");
  WIN32_FILE_ATTRIBUTE_DATA fa{};
  const bool big = GetFileAttributesExW(path, GetFileExInfoStandard, &fa) && fa.nFileSizeLow > 64 * 1024;
  FILE* f = nullptr;
  if (_wfopen_s(&f, path, big ? L"w" : L"a") != 0 || f == nullptr) return;
  SYSTEMTIME t;
  GetLocalTime(&t);
  fwprintf(f, L"%02d.%02d %02d:%02d:%02d.%03d pid %lu %ls", t.wDay, t.wMonth, t.wHour, t.wMinute, t.wSecond,
           t.wMilliseconds, GetCurrentProcessId(), what);
  if (a != -1) fwprintf(f, L" %lld", a);
  if (b != -1) fwprintf(f, L" %lld", b);
  fwprintf(f, L"\\n");
  fclose(f);
}

// The window is shown again (restored, unhidden, activated after a while, display or session changed):
// after RDP reconnects or a restore the Flutter surface sometimes stays white until something resizes it.
// Resize the Flutter view by one pixel and back - this makes Flutter draw a fresh frame of the right size.
void LastochkaNudge(HWND hwnd, HWND child) {
  if (child == nullptr || IsIconic(hwnd) || !IsWindowVisible(hwnd)) {
    LastochkaLog(L"nudge skipped: iconic/hidden", IsIconic(hwnd) ? 1 : 0, IsWindowVisible(hwnd) ? 1 : 0);
    return;
  }
  RECT r;
  if (!GetClientRect(hwnd, &r)) return;
  const int w = r.right - r.left;
  const int h = r.bottom - r.top;
  if (w < 2 || h < 2) return;
  MoveWindow(child, 0, 0, w, h - 1, FALSE);
  MoveWindow(child, 0, 0, w, h, TRUE);
  LastochkaLog(L"nudge", w, h);
}

void LastochkaScheduleKick(HWND hwnd) {
  g_lastochka_last_kick = GetTickCount64();
  SetTimer(hwnd, kLastochkaKickTimer, 250, nullptr);
}

// True when the user's own desktop is on screen (not the lock or logon screen, session not disconnected).
// The input desktop of a locked session belongs to Winlogon and cannot be opened by the app.
bool LastochkaDesktopReady() {
  HDESK desk = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS);
  if (desk == nullptr) return false;
  wchar_t name[64] = L"";
  DWORD needed = 0;
  const bool ok = GetUserObjectInformationW(desk, UOI_NAME, name, sizeof(name), &needed) != FALSE;
  CloseDesktop(desk);
  return ok && _wcsicmp(name, L"Default") == 0;
}

// After a restart on RDP reconnect the window stayed white until a click on the tray icon. The click
// brings the window to the foreground (Windows allows that only after user input) - do the same here.
bool g_lastochka_bring_front = false;
void LastochkaBringToFront(HWND hwnd) {
  HWND fg = GetForegroundWindow();
  if (fg == hwnd) return;
  const DWORD me = GetCurrentThreadId();
  const DWORD other = fg != nullptr ? GetWindowThreadProcessId(fg, nullptr) : 0;
  const bool attached = other != 0 && other != me && AttachThreadInput(me, other, TRUE) != FALSE;
  ShowWindow(hwnd, SW_SHOW);
  SetWindowPos(hwnd, HWND_TOP, 0, 0, 0, 0, SWP_NOSIZE | SWP_NOMOVE);
  BringWindowToTop(hwnd);
  const BOOL ok = SetForegroundWindow(hwnd);
  if (attached) AttachThreadInput(me, other, FALSE);
  LastochkaLog(L"bring to front: ok, foreground is us", ok ? 1 : 0, GetForegroundWindow() == hwnd ? 1 : 0);
}

// Restart Lastochka in the same state: visible window -> window, hidden in tray -> tray (ASCII only: MSVC /WX).
void LastochkaRestart(HWND hwnd) {
  wchar_t path[MAX_PATH];
  if (GetModuleFileNameW(nullptr, path, MAX_PATH) == 0) return;
  const bool visible = IsWindowVisible(hwnd) != FALSE;
  std::wstring cmd = L"\\"" + std::wstring(path) + L"\\" --restart" + (visible ? L"" : L" --hidden");
  STARTUPINFOW si{};
  si.cb = sizeof(si);
  PROCESS_INFORMATION pi{};
  // remove our tray icon first (tray_manager: main window + id 1), otherwise a dead icon stays in the tray
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd;
  nid.uID = 1;
  Shell_NotifyIconW(NIM_DELETE, &nid);
  LastochkaLog(visible ? L"restart (window visible)" : L"restart (in tray)");
  if (CreateProcessW(nullptr, cmd.data(), nullptr, nullptr, FALSE, 0, nullptr, nullptr, &si, &pi)) {
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    ExitProcess(0);
  }
}
}  // namespace
''', 1)
        i = s.index('SetChildContent(')
        j = s.index(';', i) + 1
        s = s[:j] + '\n  WTSRegisterSessionNotification(GetHandle(), NOTIFY_FOR_THIS_SESSION);' + s[j:]
        s = s.replace('  switch (message) {\n', '''  switch (message) {
    case WM_SIZE:
      if (wparam == SIZE_MINIMIZED) {
        g_lastochka_minimized = true;
      } else if ((wparam == SIZE_RESTORED || wparam == SIZE_MAXIMIZED) && g_lastochka_minimized) {
        g_lastochka_minimized = false;
        LastochkaScheduleKick(hwnd);
      }
      break;
    case WM_SHOWWINDOW:
      LastochkaLog(L"show window", static_cast<long long>(wparam));
      if (wparam == TRUE) {
        if (wcsstr(GetCommandLineW(), L"--restart") != nullptr) g_lastochka_bring_front = true;
        LastochkaScheduleKick(hwnd);
      }
      break;
    case WM_ACTIVATE:
      // switching back to Lastochka from another program: redraw, at most once per 5 seconds
      if (LOWORD(wparam) != WA_INACTIVE && GetTickCount64() - g_lastochka_last_kick > 5000) {
        LastochkaScheduleKick(hwnd);
      }
      break;
    case WM_DISPLAYCHANGE:
    case WM_DWMCOMPOSITIONCHANGED:
      LastochkaScheduleKick(hwnd);
      break;
    case kLastochkaBadgeMsg:
      LastochkaSetBadge(hwnd, static_cast<int>(wparam), lparam != 0);
      return 0;
    case WM_WTSSESSION_CHANGE:
      LastochkaLog(L"session event", static_cast<long long>(wparam));
      if (wparam == WTS_REMOTE_CONNECT || wparam == WTS_CONSOLE_CONNECT || wparam == WTS_SESSION_UNLOCK) {
        LastochkaScheduleKick(hwnd);
      }
      if (wparam == WTS_REMOTE_CONNECT || wparam == WTS_CONSOLE_CONNECT) {
        g_lastochka_reconnected = true;
      }
      // after a reconnect: restart once the session is unlocked and the desktop is really shown
      if (g_lastochka_reconnected &&
          (wparam == WTS_REMOTE_CONNECT || wparam == WTS_CONSOLE_CONNECT || wparam == WTS_SESSION_UNLOCK ||
           wparam == WTS_SESSION_LOGON)) {
        g_lastochka_tries = 0;
        SetTimer(hwnd, kLastochkaReconnectTimer, 2500, nullptr);
      }
      break;
    case WM_TIMER:
      if (wparam == kLastochkaKickTimer) {
        KillTimer(hwnd, kLastochkaKickTimer);
        if (g_lastochka_bring_front) {
          g_lastochka_bring_front = false;
          LastochkaBringToFront(hwnd);
        }
        if (flutter_controller_ && flutter_controller_->view()) {
          LastochkaNudge(hwnd, flutter_controller_->view()->GetNativeWindow());
          flutter_controller_->ForceRedraw();
        }
        // The first nudge right after the window appears is sometimes too early (after an RDP reconnect the
        // window stayed white until a second click on the tray icon, which nudged it again). Repeat it:
        // after 0.8 s, 2 s and 4 s.
        g_lastochka_redraws_left = 3;
        SetTimer(hwnd, kLastochkaRedrawTimer, 800, nullptr);
        return 0;
      }
      if (wparam == kLastochkaRedrawTimer) {
        KillTimer(hwnd, kLastochkaRedrawTimer);
        if (flutter_controller_ && flutter_controller_->view()) {
          LastochkaNudge(hwnd, flutter_controller_->view()->GetNativeWindow());
          flutter_controller_->ForceRedraw();
        }
        if (--g_lastochka_redraws_left > 0) {
          SetTimer(hwnd, kLastochkaRedrawTimer, g_lastochka_redraws_left == 2 ? 1200 : 2000, nullptr);
        }
        return 0;
      }
      if (wparam == kLastochkaReconnectTimer) {
        if (!LastochkaDesktopReady()) {
          if (g_lastochka_tries % 10 == 0) LastochkaLog(L"desktop not ready, try", g_lastochka_tries);
          // lock screen or password prompt is still shown: check again every second, up to 3 minutes,
          // then wait for the next unlock / connect event
          if (++g_lastochka_tries < 180) {
            SetTimer(hwnd, kLastochkaReconnectTimer, 1000, nullptr);
          } else {
            KillTimer(hwnd, kLastochkaReconnectTimer);
          }
          return 0;
        }
        KillTimer(hwnd, kLastochkaReconnectTimer);
        g_lastochka_reconnected = false;
        LastochkaRestart(hwnd);
        return 0;
      }
      break;
''', 1)
        return s
    edit(fw, rdp_fn)

# --- Android: тема AppCompat (нужна окну входа по отпечатку на Android 8 и старше) ---
for st in ('android/app/src/main/res/values/styles.xml', 'android/app/src/main/res/values-night/styles.xml'):
    if os.path.exists(st):
        def st_fn(s):
            s = s.replace('@android:style/Theme.Light.NoTitleBar', 'Theme.AppCompat.Light.NoActionBar')
            s = s.replace('@android:style/Theme.Black.NoTitleBar', 'Theme.AppCompat.NoActionBar')
            return s
        edit(st, st_fn)

# --- Android: экран запуска в цветах Ласточки (дальше его продолжает анимация в самом приложении) ---
launch = """<?xml version="1.0" encoding="utf-8"?>
<layer-list xmlns:android="http://schemas.android.com/apk/res/android">
    <item android:drawable="@color/lastochka_splash" />
    <item android:gravity="center" android:drawable="@mipmap/ic_launcher" />
</layer-list>
"""
for d in ('drawable', 'drawable-v21'):
    f = f'android/app/src/main/res/{d}/launch_background.xml'
    if os.path.isdir(os.path.dirname(f)):
        open(f, 'w', encoding='utf-8').write(launch)
os.makedirs('android/app/src/main/res/values', exist_ok=True)
open('android/app/src/main/res/values/lastochka_colors.xml', 'w', encoding='utf-8').write(
    '<?xml version="1.0" encoding="utf-8"?>\n<resources>\n    <color name="lastochka_splash">#2F7FE8</color>\n</resources>\n')
# Android 12+: системный экран запуска — тот же цвет
v31 = """<?xml version="1.0" encoding="utf-8"?>
<resources>
    <style name="LaunchTheme" parent="Theme.AppCompat.Light.NoActionBar">
        <item name="android:windowBackground">@drawable/launch_background</item>
        <item name="android:windowSplashScreenBackground">@color/lastochka_splash</item>
    </style>
    <style name="NormalTheme" parent="Theme.AppCompat.Light.NoActionBar">
        <item name="android:windowBackground">?android:colorBackground</item>
    </style>
</resources>
"""
for d, theme in (('values-v31', 'Theme.AppCompat.Light.NoActionBar'), ('values-night-v31', 'Theme.AppCompat.NoActionBar')):
    os.makedirs(f'android/app/src/main/res/{d}', exist_ok=True)
    open(f'android/app/src/main/res/{d}/styles.xml', 'w', encoding='utf-8').write(v31.replace('Theme.AppCompat.Light.NoActionBar', theme))

# --- macOS: защита окна от снимков экрана (настройка «Запретить снимки экрана») ---
mw = 'macos/Runner/MainFlutterWindow.swift'
if os.path.exists(mw):
    def mw_fn(s):
        if 'lastochka/window' in s:
            return s
        anchor = 'RegisterGeneratedPlugins(registry: flutterViewController)'
        code = anchor + """
    let lastochkaWindow = FlutterMethodChannel(name: "lastochka/window", binaryMessenger: flutterViewController.engine.binaryMessenger)
    lastochkaWindow.setMethodCallHandler { [weak self] call, result in
      if call.method == "protect" {
        self?.sharingType = (call.arguments as? Bool ?? false) ? .none : .readOnly
        result(true)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }"""
        return s.replace(anchor, code, 1)
    edit(mw, mw_fn)

# --- Android 12+: не переносить данные ни в облако, ни на новый телефон ---
if os.path.isdir('android/app/src/main/res'):
    os.makedirs('android/app/src/main/res/xml', exist_ok=True)
    with open('android/app/src/main/res/xml/data_extraction_rules.xml', 'w', encoding='utf-8') as f:
        f.write("""<?xml version="1.0" encoding="utf-8"?>
<data-extraction-rules>
    <cloud-backup>
        <exclude domain="root"/><exclude domain="file"/><exclude domain="database"/><exclude domain="sharedpref"/><exclude domain="external"/>
    </cloud-backup>
    <device-transfer>
        <exclude domain="root"/><exclude domain="file"/><exclude domain="database"/><exclude domain="sharedpref"/><exclude domain="external"/>
    </device-transfer>
</data-extraction-rules>
""")
