# Mobo Delivery

![Flutter](https://img.shields.io/badge/Flutter-%2302569B.svg?style=for-the-badge&logo=Flutter&logoColor=white)
![Dart](https://img.shields.io/badge/Dart-0175C2?style=for-the-badge&logo=dart&logoColor=white)
![Android](https://img.shields.io/badge/Android-3DDC84?style=for-the-badge&logo=android&logoColor=white)
![iOS](https://img.shields.io/badge/iOS-000000?style=for-the-badge&logo=ios&logoColor=white)
![Odoo](https://img.shields.io/badge/Odoo-14--19-875A7B.svg?style=for-the-badge&logo=odoo&logoColor=white)
![License](https://img.shields.io/badge/license-Apache%202.0-blue.svg?style=for-the-badge)

**Mobo Delivery** is a mobile app built with Flutter that brings Odoo deliveries to drivers,
warehouse staff and logistics coordinators. It plans multi-stop routes from your Odoo pickings,
lets you process deliveries with lots and serial numbers, capture signatures and attach proof of
delivery, and keeps working when the connection drops.

## Key Features

### Home

- **At-a-glance dashboard** — Delivery counts, quick actions and the pickings that need attention

### Pickings

- **Picking Management** — View and process deliveries and receipts
- **Lots & Serial Numbers** — Change the lot or serial on a delivery line, split quantities, add
  or remove lines, the same way as Odoo's Detailed Operations
- **Validate with Backorders** — Odoo's own backorder flow when less than the demand is picked
- **Search, Filter & Group** — Filter by status, scheduled date and deadline; group lists and
  collapse groups
- **Create Pickings** — Create new transfers directly from the app

### Route Planning & Navigation

- **Multi-Stop Routes** — Build a route from the open deliveries you select in Odoo
- **Live GPS Tracking** — Location marker with heading (gyroscope-assisted rotation)
- **Driving, Cycling & Walking** — Route and remaining distance/time for each mode
- **Route Alerts** — Visual and audio feedback while navigating
- **Add Stops On-the-Fly** — Extend a route during delivery
- **Open in Maps** — Hand the route over to Google Maps or another maps app on the device

### Returns

- **Return Management** — Return delivered products, with the quantity still returnable shown
  and over-returns refused

### Delivery Proof & Documentation

- **Digital Signature Capture** — Draw or upload a signature in the app
- **Attach Documents** — Upload photos, PDFs and proof of delivery, and preview images and PDFs
  in the app

### Works Offline

- **Offline Mode** — Keep working with cached pickings when the server can't be reached, with a
  clear offline banner
- **Sync Center** — Changes made offline are queued and synced when the connection returns

### Security & Usability

- **App Lock** — Fingerprint / Face ID or device passcode
- **Two-Factor Login** — Supports Odoo accounts with two-factor authentication
- **Multi-Company & Multi-Account** — Switch Odoo companies and accounts without logging out
- **Dark Mode** — Comfortable to use in low light
- **Polished UI** — Lottie animations, HugeIcons, shimmer loading and smooth transitions

## Screenshots

<div>
  <img src="assets/images/git/home.png" width="200" height="500" style="margin:8px;" />
  <img src="assets/images/git/picking_details.png" width="200" height="500" style="margin:8px;" />
  <img src="assets/images/git/route.png" width="200" height="500" style="margin:8px;" />
  <img src="assets/images/git/lots.png" width="200" height="500" style="margin:8px;" />
</div>

## Technology Stack

- **Frontend**: Flutter (Dart)
- **State Management** — BLoC + Provider
- **Offline Storage** — Hive (hive_ce)
- **Maps & Navigation** — flutter_map with TomTom map tiles, routing and search
- **Signature Capture** — signature
- **File Picking** — file_picker
- **Backend Integration** — Odoo JSON-RPC (odoo_rpc)
- **Connectivity** — connectivity_plus
- **Audio Feedback** — audioplayers
- **Sensors** — sensors_plus
- **UI** — HugeIcons, Lottie
- **Authentication** — local_auth (biometrics) and Odoo session management

## Getting Started

### Prerequisites

- Flutter SDK (latest stable)
- Odoo Instance (v14 or higher recommended)
- A TomTom API key (map tiles, routing and search) — get one at
  [developer.tomtom.com](https://developer.tomtom.com)
- Android Studio or VS Code

### Installation

1. **Clone the repository**
   ```bash
   git clone https://github.com/mobo-open-source/mobo_delivery.git
   cd mobo_delivery
   ```

2. **Install dependencies**
   ```bash
   flutter pub get
   ```

3. **Generate code (Hive adapters, etc.)**
   ```bash
   dart run build_runner build --delete-conflicting-outputs
   ```

4. **Set up environment files**

   Copy the example files and fill in your values:

   ```bash
   cp .env.example .env
   cp android/local.properties.example android/local.properties
   cp android/key.properties.example android/key.properties   # release builds only
   ```

   **`.env`**:
   ```
   ENCRYPTION_KEY=your_32_character_secret_key_here
   TOMTOM_API_KEY=your_tomtom_api_key
   ```

   `ENCRYPTION_KEY` must be exactly 32 characters. It encrypts the map key that can be saved on
   the Odoo company from the app. `.env`, `local.properties` and `key.properties` are gitignored
   and must never be committed.

5. **Run the application**
   ```bash
   flutter run
   ```

## Configuration

1. **Server Connection**: On first launch, enter your Odoo server URL and choose the database.
2. **Authentication**: Log in with your Odoo credentials (two-factor accounts are supported).
   App Lock can be turned on from Settings.

## Contributing

Contributions are welcome: see [CONTRIBUTING.md](CONTRIBUTING.md). Report security problems as described in [SECURITY.md](SECURITY.md).

## License

See the [LICENSE](LICENSE) file for the main license and [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) for details on included dependencies and their respective licenses.

## Maintainers

**Team Mobo at Cybrosys Technologies**
- Email: [cybroplay@gmail.com](mailto:cybroplay@gmail.com)
- Website: [cybrosys.com](https://www.cybrosys.com)
