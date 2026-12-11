# ESignLocal — On-Device iOS IPA Signer & 7-Day Auto-Refresh Suite

**ESignLocal** is an open-source iOS IPA signer/installer paired with a **Windows PC Companion** and a **macOS GitHub Actions IPA build workflow**.

## Important Apple iOS Realities (Free Apple ID vs Paid Cert)
- **7-Day Limit & 3-App Cap (Free Apple ID)**: On non-jailbroken iPhones, apps signed with a Free Apple ID expire every **7 days** and iOS allows at most **3 active sideloaded apps** (including ESignLocal itself).
- **Why On-Device Auto-Refresh Needs Loopback or PC Companion**: Free Apple IDs do not include Apple's `NetworkExtension` entitlement, so an app signed with a Free Apple ID cannot create its own built-in VPN tunnel. Therefore, ESignLocal supports two real refresh methods:
  1. **PC Companion (Wi-Fi LAN)** — Run `python pc-companion/companion.py daemon` on your Windows PC. Whenever your iPhone and PC are on the same Wi-Fi, ESignLocal and the daemon automatically push refreshed IPAs before the 7-day expiry.
  2. **On-Device Loopback VPN** — Generate a one-time `.mobiledevicepairing` file via `python pc-companion/companion.py pair`, import it into ESignLocal, and enable a free App Store loopback VPN (such as **StosVPN** or WireGuard loopback) when refreshing on-device.
- **Paid / Distribution `.p12` + `.mobileprovision`**: If you import a 1-year `.p12` + `.mobileprovision`, ESignLocal signs IPAs on-device with native iOS `Security.framework` + `MachOParser` + `ZipArchive` and installs via `itms-services://`.

---

## Project Structure
- `ios-app/` — Native SwiftUI iOS app (`ESignLocal`), `ZipArchive` (zlib), `MachOParser` (64-bit & FAT universal + dylib injection), `CodeSignerService` (`SecPKCS12Import`, `CodeDirectory` v20400, CMS `SignedData`), `AutoRefreshManager` (`BGAppRefreshTask` + local expiry alerts), and `project.yml` (XcodeGen).
- `pc-companion/` — Windows Python CLI & LAN Wi-Fi auto-refresh daemon (`companion.py`) + unit tests (`tests/test_companion.py`).
- `.github/workflows/build-ipa.yml` — Automated `macos-latest` Xcode build that compiles `ESignLocal-unsigned.ipa` (no Mac required).

---

## Step 1: Build `ESignLocal.ipa` (From Windows — No Mac Needed)
- **Option 1 (Codemagic — Recommended)**:
  1. Sign in to [codemagic.io](https://codemagic.io) with your GitHub account.
  2. Add this repository (`ESignLocal`), select **codemagic.yaml**, and click **Start new build**.
  3. Download **`ESignLocal-unsigned.ipa`** from the **Artifacts** panel once finished.
- **Option 2 (GitHub Actions)**:
  1. Open the **Actions** tab → **Build ESignLocal IPA** → download **`ESignLocal-unsigned-ipa`**.
- **Option 3 (Local Mac with Xcode)**:
  Run `cd ios-app && xcodegen generate` and build `ESignLocal.xcodeproj`.

## Step 2: Install `ESignLocal` onto Your iPhone from Windows
- Use **Sideloadly** (with your Free Apple ID to sign & install `ESignLocal-unsigned.ipa` onto your iPhone), **or** sign with your `.p12` and install via `pc-companion`:
  ```powershell
  cd pc-companion
  pip install -r requirements.txt
  python companion.py install path\to\ESignLocal-signed.ipa
  ```
- On your iPhone: **Settings → General → VPN & Device Management → Trust your Apple ID**.

## Step 3: Set Up Auto-Refresh
### Option A: Wi-Fi LAN Auto-Refresh (Recommended from Windows)
1. Plug your iPhone into Windows once and run:
   ```powershell
   cd pc-companion
   pip install -r requirements.txt
   python companion.py pair
   python companion.py daemon
   ```
2. Note the printed LAN URL (e.g. `http://192.168.1.50:8787`) and enter it in **ESignLocal → Settings → PC Companion LAN URL**.
3. In **ESignLocal → Refresh & Auto**, set Refresh Mode to **PC Companion (Wi-Fi LAN)**.

### Option B: On-Device Loopback Refresh
1. Copy `device.mobiledevicepairing` (created by `python companion.py pair`) to your iPhone Files app.
2. Import it in **ESignLocal → Refresh & Auto → Import .mobiledevicepairing**.
3. Turn on your loopback VPN app (e.g., StosVPN) when the 48h/24h/6h reminder notification arrives and tap **Refresh All Now**.

## Manual Updates
- Open **Updates → Check for Updates** to compare installed apps with the configured app sources. Choose **Download, Sign & Install** to update a matching app using its saved signing method.
- ESignLocal checks the latest published GitHub Release. To publish an update, create a GitHub Release with a version tag such as `v1.0.1`; the workflow builds an unsigned IPA, sets its version from the tag, and attaches it to the release.
- Installing ESignLocal in place requires signing with the same Apple Developer team as the installed copy. Sign-in, pairing, and an available certificate may be required. iOS does not permit silent background self-installation.
