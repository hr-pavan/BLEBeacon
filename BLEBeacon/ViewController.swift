import UIKit
import WebKit
import CoreBluetooth
import CoreLocation

class ViewController: UIViewController {

    // MARK: - Properties

    private var peripheralManager: CBPeripheralManager!
    private var isBeaconActive = false
    private let beaconUUID = UUID(uuidString: "8EC76EA3-6668-48DA-9866-75BE8BC86F4D")!
    private var bleBridge: WebBLEBridge!
    private var webView: WKWebView!

    // MARK: - UI

    private lazy var beaconButton: UIButton = {
        var config = UIButton.Configuration.filled()
        config.title = "Start Broadcasting BLE Beacon"
        config.baseBackgroundColor = .systemBlue
        config.cornerStyle = .medium
        let button = UIButton(configuration: config)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.addTarget(self, action: #selector(toggleBeacon), for: .touchUpInside)
        return button
    }()

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        setupWebView()
        setupLayout()
        peripheralManager = CBPeripheralManager(delegate: self, queue: nil)
        loadWebView()
    }

    private func setupWebView() {
        bleBridge = WebBLEBridge(viewController: self)
        let config = WKWebViewConfiguration()
        bleBridge.configure(config.userContentController)
        webView = WKWebView(frame: .zero, configuration: config)
        webView.translatesAutoresizingMaskIntoConstraints = false
        bleBridge.setWebView(webView)
        bleBridge.onConnectionStateChanged = { [weak self] connected in
            guard let self else { return }
            var cfg = self.beaconButton.configuration
            cfg?.baseBackgroundColor = connected ? .systemGreen : (self.isBeaconActive ? .systemRed : .systemBlue)
            self.beaconButton.configuration = cfg
        }
    }

    // MARK: - Setup

    private func setupLayout() {
        view.addSubview(beaconButton)
        view.addSubview(webView)

        NSLayoutConstraint.activate([
            beaconButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            beaconButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            beaconButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            beaconButton.heightAnchor.constraint(equalToConstant: 50),

            webView.topAnchor.constraint(equalTo: beaconButton.bottomAnchor, constant: 16),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func loadWebView() {
        let url = URL(string: "https://main.dfpkh32im8rz3.amplifyapp.com")!
        webView.load(URLRequest(url: url))
    }

    // MARK: - Beacon

    @objc private func toggleBeacon() {
        isBeaconActive ? stopBeacon() : startBeacon()
    }

    private func startBeacon() {
        guard peripheralManager.state == .poweredOn else {
            showAlert("Bluetooth is not available. Please enable Bluetooth in Settings.")
            return
        }

        let region = CLBeaconRegion(uuid: beaconUUID, major: 1, minor: 1, identifier: "com.santhoshp.siotBeacon")
        let nsDict = region.peripheralData(withMeasuredPower: nil)
        guard let peripheralData = nsDict as? [String: Any], !peripheralData.isEmpty else {
            showAlert("Failed to build beacon advertising data.")
            return
        }
        var advertisingData = peripheralData
        advertisingData[CBAdvertisementDataLocalNameKey] = "SIOT Hawk"
        peripheralManager.startAdvertising(advertisingData)
    }

    private func stopBeacon() {
        peripheralManager.stopAdvertising()
        setButtonState(active: false)
    }

    private func setButtonState(active: Bool) {
        isBeaconActive = active
        var config = beaconButton.configuration
        config?.title = active ? "Stop Broadcasting BLE Beacon" : "Start Broadcasting BLE Beacon"
        config?.baseBackgroundColor = active ? .systemRed : .systemBlue
        beaconButton.configuration = config
    }

    private func showAlert(_ message: String) {
        let alert = UIAlertController(title: "BLE Beacon", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }
}

// MARK: - CBPeripheralManagerDelegate

extension ViewController: CBPeripheralManagerDelegate {

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        switch peripheral.state {
        case .poweredOff:
            if isBeaconActive {
                setButtonState(active: false)
                showAlert("Bluetooth was turned off. Beacon stopped.")
            }
        case .unauthorized:
            showAlert("Bluetooth access is not authorized. Please allow it in Settings.")
        default:
            break
        }
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if let error = error {
            setButtonState(active: false)
            showAlert("Failed to start beacon: \(error.localizedDescription)")
        } else {
            setButtonState(active: true)
        }
    }
}
