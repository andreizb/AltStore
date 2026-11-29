# AltStore

> AltStore is an alternative app store for non-jailbroken iOS devices. 

[![Swift Version](https://img.shields.io/badge/swift-5.0-orange.svg)](https://swift.org/)
[![License: AGPL v3](https://img.shields.io/badge/License-AGPL%20v3-blue.svg)](https://www.gnu.org/licenses/agpl-3.0)
[![PRs Welcome](https://img.shields.io/badge/PRs-welcome-brightgreen.svg?style=flat-square)](http://makeapullrequest.com)

AltStore is an iOS application that allows you to sideload other apps (.ipa files) onto your iOS device with just your Apple ID. AltStore resigns apps with your personal development certificate and sends them to a desktop app, AltServer, which installs the resigned apps back to your device using iTunes WiFi sync. To prevent apps from expiring, AltStore will also periodically refresh your apps in the background when on the same WiFi as AltServer.

For the initial release, I focused on building a solid foundation for distributing my own apps — primarily Delta, [my all-in-one emulator for iOS](https://github.com/rileytestut/Delta). Now that Delta has been released, however, I'm beginning work on adding support for *anyone* to list and distribute their apps through AltStore (contributions welcome! 🙂).

## Features
- Installs apps over WiFi using AltServer
- Resigns and installs any app with your Apple ID
- Refreshes apps periodically in the background to prevent them from expiring (when on same WiFi as AltServer)
- Handles app updates directly through AltStore 

## Minimum Project Requirements
- Xcode 15
- Swift 5.9
- iOS 14.0 (AltStore)
- macOS 11.0 (AltServer)

## Project Overview

### AltStore
AltStore is a just regular, sandboxed iOS application. The AltStore app target contains the vast majority of AltStore's functionality, including all the logic for downloading and updating apps through AltStore. AltStore makes heavy use of standard iOS frameworks and technologies most iOS developers are familiar with, such as:
* Core Data
* Storyboards/Nibs
* Auto Layout
* Background App Refresh
* Network.framework (new in iOS 12)

### AltServer
AltServer is also just a regular, sandboxed macOS application. AltServer is significantly less complex than AltStore though, and for that reason consists of only a handful of files.

### AltKit
AltKit is a shared framework that includes common code between AltStore and AltServer.

### AltSign
AltSign is my internal framework used by both AltStore and AltServer to communicate with Apple's servers and resign apps. For more info, check the [AltSign repo](https://github.com/rileytestut/altsign).

### Roxas
Roxas is my internal framework used across all my iOS projects, developed to simplify a variety of common tasks used in iOS development. For more info, check the [Roxas repo](https://github.com/rileytestut/roxas).

## Compilation Instructions
AltStore and AltServer are both fairly straightforward to compile and run if you're already an iOS or macOS developer. To compile AltStore and/or AltServer:

1. Clone the repository 
	``` 
	git clone https://github.com/rileytestut/AltStore.git
	```
2. Update submodules: 
	```
	cd AltStore 
	git submodule update --init --recursive
	```
3. Open `AltStore.xcworkspace` and select the AltStore project in the project navigator. On the `Signing & Capabilities` tab, change the team from `Yvette Testut` to your own account.
4. **(AltStore only)** Change the value for `ALTDeviceID` in the Info.plist to your device's UDID. Normally, AltServer embeds the device's UDID in AltStore's Info.plist during installation. When running through Xcode you'll need to set the value yourself or else AltStore won't resign (or even install) apps for the proper device.
5. **(AltStore only)** Change the value for `ALTServerID` in the Info.plist to your AltServer's serverID. This is embedded by AltServer during installation to help AltStore distinguish between multiple AltServers on the same network, and you can find this by using a Bonjour browsing application and noting the serverID advertised by AltServer. This isn't strictly necessary, because if AltStore can't find the AltServer with the embedded serverID it still falls back to trying another AltServer. However, this will help in cases where there are multiple AltServers running (plus the error messages are more helpful).
6. Build + run app! 🎉

## tvOS development build

The `AltStoreTV` target browses AltStore sources, verifies pairing over LocalDevVPN, and signs apps with imported development credentials. App Store Connect team keys can request new development profiles. Classic's Apple Account sign-in is still in development. This workflow still needs verification on Apple TV hardware.

Use **Browse** to search across added sources by name, subtitle, developer, or bundle identifier. Browse also shows featured apps, categories, and sorting. **News** shows announcements from your sources. Open an app to see its releases, screenshots, and permissions listed by the source. Choose **My Apps** to update, refresh, or remove installed apps, or to install a tvOS **IPA from URL** over HTTPS. Removing an app removes its local data.

In **Sources**, preview a catalog before adding it or browse **Recommended Sources** from AltStore Classic. The recommendations can include catalogs whose apps target other Apple devices.

1. On an Apple Silicon Mac with Xcode and the tvOS SDK installed, initialize the submodules and build the tvOS transport and signing libraries.

   ```sh
   git submodule update --init --recursive
   rustup target add aarch64-apple-tvos aarch64-apple-tvos-sim
   bash AltStoreTV/build-idevice.sh
   bash AltStoreTV/build-signing.sh
   ```

2. Open `AltStore.xcworkspace`, select the `AltStoreTV` scheme, and run it on your Apple TV using your Apple Developer team. In the target's Signing & Capabilities settings, choose a bundle identifier registered to your team. Keep that identifier for future installs of AltStore.
3. On the Apple TV, open **Settings → Remotes and Devices → Remote App and Devices**. On the computer, look up the TV's `_remotepairing-manual-pairing._tcp` service to get its network address and port. On macOS, `dns-sd -B _remotepairing-manual-pairing._tcp local` lists instances, and `dns-sd -L "<instance>" _remotepairing-manual-pairing._tcp local` resolves one.
4. Run the pinned `pair_apple_tv` tool in a private directory, using your TV's address and port. Enter the PIN shown on your TV when prompted. The tool saves `atv_pairing_file.plist` in the current directory.

   ```sh
   umask 077
   cargo run --manifest-path "<checkout>/Dependencies/idevice/Cargo.toml" \
     --locked --package idevice-tools --bin pair_apple_tv --no-default-features --features ring \
     -- "<tv-ip>" "<manual-pairing-port>"
   ```

5. Look up the port from the TV's paired `_remotepairing._tcp` service. In Xcode's device window, download the AltStoreTV app container. Run the setup command to place the import files in its `AppData/Library/Caches` directory. Add the signing options from the next section if you plan to sign apps on Apple TV. [Xcode app container instructions](https://help.apple.com/xcode/mac/current/en.lproj/dev816c242e1.html)

   ```sh
   python3 AltStoreTV/prepare-setup.py \
     --app-data "<container>.xcappdata/AppData" \
     --pairing-record "<path>/atv_pairing_file.plist" \
     --port "<paired-service-port>"
   ```

6. Replace the container on the Apple TV with the prepared copy. Connect LocalDevVPN with its default peer address. Open **Settings → Apple TV Pairing → Import from App Data**. AltStore verifies the pairing and checks for the file transfer and app installation services before saving the record to the TV's Keychain and removing the imported file. You can also enter the Base64 pairing record and port manually with **Verify and Save**. [LocalDevVPN for Apple TV](https://apps.apple.com/app/localdevvpn/id6755608044)
7. To test installation with the helper off, add an HTTPS AltStore source containing a tvOS IPA signed for your Apple TV. Open its app page and select **Install Signed IPA** for that version. Confirm that the app appears on the Home Screen and opens.

If the saved port stops responding, AltStore checks Bonjour for the pairing service on this Apple TV and retries the connection through LocalDevVPN using the saved pairing record.

You can run the setup command again with the same inputs. If AltStore confirms the Keychain save and asks you to retry the import, you can retry on Apple TV to remove the staged file.

### Sign on Apple TV with a development certificate

1. Export your development certificate and private key as a PKCS#12 file. Obtain current tvOS development profiles issued by Apple for that certificate, your TV's device identifier, and the exact bundle identifiers of the apps and their extensions.
2. Add `--certificate "<certificate>.p12"`, `--device-id "<Apple TV device identifier>"`, and `--profile "<profile>.mobileprovision"` to the setup command. Repeat `--profile` for each app or extension. The command prompts for the certificate password and writes `AltStoreSigning.plist` beside the pairing file.
3. Replace the app container with both files in place. After importing the pairing, open **Settings → Developer Signing → Import from App Data**. AltStore saves the identity to the device's Keychain and removes the imported file. Keep the setup files with your other private signing credentials.
4. Open a version in the AltStore catalog and choose **Sign and Install**. On-device signing uses the saved identity and profiles while they are valid.

### Renew profiles from Apple TV

1. On the setup computer, register the Apple TV and the exact bundle IDs of the apps and their extensions with the Apple Developer team. Register the capabilities those apps need and use a development certificate from the same team.
2. Along with `--certificate` and `--device-id`, pass `--team-key "<team key>.p8"`, `--issuer-id "<issuer ID>"`, and `--key-id "<key ID>"` to the setup command. The key needs permission to read bundle IDs, certificates, and devices and to create profiles. You can omit `--profile` when obtaining all profiles from Apple. Import the file in **Developer Signing** as above. This route uses an Apple Developer Program team with access to the App Store Connect API.
3. In a catalog version's **Install** menu choose **Renew Profile and Install**. AltStore requests a tvOS development profile for each bundle ID and uses the saved certificate to sign and reinstall the app. It shows the earliest expiration across the app and its extensions after a successful install.
4. Open **My Apps** to see the installed versions and their profile expiration dates. Apps installed with **Renew Profile and Install** support **Refresh** and **Refresh All Apps**. AltStore saves a copy of the verified release when space is available. If tvOS clears the cache, AltStore retrieves the release from its original URL and checks it against the saved checksum. Refresh still connects to Apple for a valid provisioning profile.

Enable **Settings → Background Refresh** to renew eligible apps and AltStore when their profiles expire within 48 hours. AltStore checks for LocalDevVPN while it is open and when tvOS runs its scheduled task. tvOS chooses when to run background tasks. Refreshing AltStore itself can close it. You can also refresh manually from **My Apps**.

Open **Settings → Refresh Attempts** to review manual and automatic refreshes, and **Settings → Error Log** for installation and setup errors. Use **My Apps → Check Installed Apps** after deleting an app from the Apple TV Home Screen. AltStore keeps the original install details so you can select **Reinstall** for a missing app.

On Apple TV, links using the Classic `altstore://` and `altstore-classic://` schemes can open search, find an app in a saved source, or fill in the URL for a source or IPA. Confirm adding the source or installing the IPA with the remote.

AltStore uses the source's Classic `minOSVersion` and `maxOSVersion` fields to choose compatible releases. It also checks the IPA's own minimum tvOS version before installing.

Apple documents the team-key token format and the profile creation endpoint. [API tokens](https://developer.apple.com/documentation/appstoreconnectapi/generating-tokens-for-api-requests), [Create a profile](https://developer.apple.com/documentation/appstoreconnectapi/post-v1-profiles)

### Use a bundle identifier registered to your team

If the catalog app's bundle ID belongs to another developer, register an alternate ID with your Apple Developer team and add `--bundle-id "com.example.player=com.yourteam.player"` to the setup command. Repeat the option for each app with an alternate ID. An extension such as `com.example.player.TopShelf` needs the corresponding registered ID `com.yourteam.player.TopShelf`. For imported profiles, use profiles issued for the alternate app and extension IDs.

Choose **Sign and Install** or **Renew Profile and Install**. AltStore checks the IPA against the source's original bundle ID before signing, then records the installed ID for subsequent installs and refreshes. Configure the alternate ID before the first install. Apps with explicit App Groups or Keychain groups need their original identifiers in this workflow.

You can also add `--bundle-prefix "com.yourteam.altstore"` at setup and use a team key with permission to register bundle IDs. When you choose **Renew Profile and Install** for a new app, AltStore generates a stable identifier under the prefix and registers it and its extension IDs with Apple as needed. An explicit `--bundle-id` takes precedence. This option covers apps that can use default capabilities. [Register a bundle identifier](https://developer.apple.com/documentation/appstoreconnectapi/post-v1-bundleids)

### Renew AltStore itself

Before AltStore's own profile expires, open **My Apps** and select **Refresh** on the **AltStore** row. Use a certificate and team key from the Apple Developer team that signed the initial install. AltStore makes a temporary copy of its installed app, requests a new profile with the same application identifier, and reinstalls the signed copy through LocalDevVPN when Apple provides a later expiration date. This uses the existing on-device copy, so there is no AltStore source URL to set up.

With the helper computer off, reopen AltStore from the Home Screen after it refreshes. Confirm it displays the later expiration date in **My Apps** and that the saved pairing, signing identity, and sources still appear.

Connect LocalDevVPN and use **Refresh** while AltStore can still open. LocalDevVPN provides the connection for installation. If AltStore's own profile has expired, reinstall AltStore with a valid development profile before refreshing the other apps.

### Install or recover AltStore TV from a Mac

Open Xcode once to check that the intended Apple Account and a valid Apple Development signing identity are available. Pair the Apple TV in Xcode Device Hub and keep it reachable from the Mac. Copy and run this command in Terminal.

```sh
/bin/bash -o pipefail -c '/usr/bin/curl --fail --silent --show-error --location --proto "=https" --proto-redir "=https" https://raw.githubusercontent.com/andreizb/AltStore/37af8eabd21817b2a816b356d6f898f71719ea69/AltStoreTV/install-once.py | /usr/bin/python3 -'
```

The command uses the paired Apple TV and the installed app's signing team when Xcode can identify them. It prompts in Terminal when there is more than one choice or when the installed app's team needs confirmation. The optional `--team`, `--device`, and `--bundle-id` flags let you specify a target in advanced setups. A signing conflict stops the install and preserves the existing copy and its data.

The script downloads a pinned source revision and places its checkout, Rust toolchain, build products, and command results in a private temporary directory. It verifies the signed app and reports the provisioning profile's real expiration date after installation. It removes that directory on completion, failure, or interruption. Xcode manages its own account, Keychain, and provisioning cache as usual. The script does not clear or reset them.

This command is a manual install or recovery, including after a Personal Team profile has expired. It uses the Mac only while the command is running. It does not provide automatic profile renewal in the Apple TV app.

### Renew the development certificate

Open **Settings → Developer Signing → Check Certificate Expiration** to look up the active certificate using the team key. Before it expires, choose **Renew Signing Certificate** to request a new Apple Development certificate. The team key needs permission to create certificates and Apple needs an available certificate slot. AltStore generates the private key on Apple TV and saves it in the device's Keychain.

Choose **View App IDs** in **Developer Signing** to see the bundle identifiers registered to the configured team.

Once Apple issues the certificate, use **Refresh All Apps**, then refresh AltStore itself. **Renew Profile and Install** and **Refresh** use the new certificate. **Sign and Install** uses the imported certificate and its matching profiles. If the request loses its connection, use **Check Pending Request** to recover the issued certificate after Apple lists it. [Create a certificate](https://developer.apple.com/documentation/appstoreconnectapi/post-v1-certificates)

### Verify installation and refresh on Apple TV

Build the test app on the setup Mac. Pass the HTTPS directory from which the Apple TV will download the test source and IPA.

```sh
python3 AltStoreTV/SmokeTest/build-source.py \
  --output build/tvos-smoke-test --base-url "https://your-host.example/tvos-test/" --include-update
```

1. Put `source.json`, `SmokeTest.ipa`, and `SmokeTest-1.1.ipa` on the HTTPS host. Keep all three files available at the same URLs throughout the test. The test app uses the signing identity in AltStore. Configure `--bundle-prefix` to have AltStore register an ID for it, or build it with `--bundle-id` set to an ID already registered to your team.
2. Finish the one-time setup and shut down the setup Mac. With LocalDevVPN connected, add the test source in AltStore. In the test app's **Versions** section, choose **Install 1.0** and then **Renew Profile and Install**.
3. Open **AltStore tvOS Test** from the Home Screen, select **Save Test Value**, and return to the Home Screen.
4. With the Mac still off, open AltStore and refresh the test app from **My Apps**. Confirm AltStore reports success, then reopen the test app and check its saved value. The first refresh may reuse a profile issued the same day. To verify Apple grants a new expiration date, repeat the refresh on a later UTC day and compare the two dates.
5. Select **Check Installed Apps** in **My Apps** and confirm that AltStore finds the test app. Open its details in **My Apps**, select **Update to 1.1**, and reopen it from the Home Screen. Confirm that it shows **Version 1.1** and the saved value from step 3.
6. Use the **AltStore** row in **My Apps** to verify self-refresh while AltStore's profile is valid. After reopening AltStore, check the new expiration date and the **Refresh Attempts** screen. Keep the Mac off throughout the test.

## Licensing

Due to the licensing of some dependencies used by AltStore, I have no choice but to distribute AltStore under the **AGPLv3 license**. That being said, my goal for AltStore is for it to be an open source project *anyone* can use without restrictions, so I explicitly give permission for anyone to use, modify, and distribute all *my* original code for this project in any form, with or without attribution, without fear of legal consequences (dependencies remain under their original licenses, however).

## Contact Me

* Email: riley@altstore.io
* Mastodon (Preferred): [@rileytestut@mastodon.social](https://mastodon.social/@rileytestut)
* Twitter (Less active nowadays): [@rileytestut](https://twitter.com/rileytestut)

Questions about AltStore in general? Make sure to read the FAQ at https://altstore.io/faq/
