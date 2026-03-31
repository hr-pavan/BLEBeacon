import UIKit
import WebKit
import CoreBluetooth

// Prevents retain cycle with WKUserContentController
private class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?
    init(_ delegate: WKScriptMessageHandler) { self.delegate = delegate }
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(ucc, didReceive: message)
    }
}

class WebBLEBridge: NSObject {
    private weak var webView: WKWebView?
    weak var viewController: UIViewController?

    private var centralManager: CBCentralManager!

    // Scanning
    private var scanCallbackId: String?
    private var discoveredPeripherals: [String: CBPeripheral] = [:]

    // Pending callbacks
    private var connectCallbacks:  [String: String] = [:]  // peripheralUUID -> callbackId
    private var serviceCallbacks:  [String: (id: String, uuid: CBUUID?, all: Bool)] = [:]  // peripheralUUID -> ...
    private var charCallbacks:     [String: (id: String, uuid: CBUUID?, all: Bool)] = [:]  // serviceId -> ...
    private var readCallbacks:     [String: String] = [:]  // charId -> callbackId
    private var writeCallbacks:    [String: String] = [:]  // charId -> callbackId
    private var notifyCallbacks:   [String: String] = [:]  // charId -> callbackId

    // GATT maps
    private var serviceMap:  [String: (CBPeripheral, CBService)] = [:]         // serviceId -> (peripheral, service)
    private var charMap:     [String: (CBPeripheral, CBCharacteristic)] = [:]  // charId -> (peripheral, char)

    var onConnectionStateChanged: ((Bool) -> Void)?
    private var connectedCount = 0

    init(viewController: UIViewController) {
        self.viewController = viewController
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: .main)
    }

    func configure(_ ucc: WKUserContentController) {
        ucc.add(WeakScriptMessageHandler(self), name: "bleBridge")
        ucc.addUserScript(WKUserScript(source: Self.jsPolyfill, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }

    func setWebView(_ wv: WKWebView) { webView = wv }

    // MARK: - JS communication

    private func resolve(_ callbackId: String, result: String = "null") {
        webView?.evaluateJavaScript("window.__bleResolve('\(callbackId)',\(result),null);")
    }

    private func reject(_ callbackId: String, _ error: String) {
        let e = error
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        webView?.evaluateJavaScript("window.__bleResolve('\(callbackId)',null,'\(e)');")
    }

    private func sendNotification(charId: String, data: Data) {
        let hex = data.map { String(format: "%02x", $0) }.joined()
        webView?.evaluateJavaScript("window.__bleNotify('\(charId)','\(hex)');")
    }

    // MARK: - Helpers

    private func svcId(_ peripheral: CBPeripheral, _ service: CBService) -> String {
        "\(peripheral.identifier.uuidString)/\(service.uuid.uuidString)"
    }

    private func cId(_ peripheral: CBPeripheral, _ service: CBService, _ char: CBCharacteristic) -> String {
        "\(peripheral.identifier.uuidString)/\(service.uuid.uuidString)/\(char.uuid.uuidString)"
    }

    private func expandUUID(_ uuid: CBUUID) -> String {
        let s = uuid.uuidString.lowercased()
        return s.count == 4 ? "0000\(s)-0000-1000-8000-00805f9b34fb" : s
    }

    private func hexToData(_ hex: String) -> Data {
        var data = Data()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            if let b = UInt8(hex[i..<j], radix: 16) { data.append(b) }
            i = j
        }
        return data
    }
}

// MARK: - WKScriptMessageHandler

extension WebBLEBridge: WKScriptMessageHandler {
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }
        let cbId = body["callbackId"] as? String ?? ""

        switch action {
        case "requestDevice":             requestDevice(cbId, body)
        case "connect":                   connect(cbId, body)
        case "disconnect":                disconnect(body)
        case "getPrimaryService":         getService(cbId, body, all: false)
        case "getPrimaryServices":        getService(cbId, body, all: true)
        case "getCharacteristic":         getCharacteristic(cbId, body, all: false)
        case "getCharacteristics":        getCharacteristic(cbId, body, all: true)
        case "readValue":                 readValue(cbId, body)
        case "writeValue":                writeValue(cbId, body, withResponse: true)
        case "writeValueWithoutResponse": writeValue(cbId, body, withResponse: false)
        case "startNotifications":        setNotify(cbId, body, enabled: true)
        case "stopNotifications":         setNotify(cbId, body, enabled: false)
        default:                          reject(cbId, "Unknown action: \(action)")
        }
    }

    private func requestDevice(_ cbId: String, _ body: [String: Any]) {
        guard centralManager.state == .poweredOn else {
            reject(cbId, "Bluetooth is not powered on"); return
        }

        var serviceUUIDs: [CBUUID]? = nil
        if let optStr = body["options"] as? String,
           let data = optStr.data(using: .utf8),
           let opts = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let filters = opts["filters"] as? [[String: Any]] {
            let uuids = filters.flatMap { f -> [CBUUID] in
                guard let svcs = f["services"] as? [Any] else { return [] }
                return svcs.compactMap { s -> CBUUID? in
                    if let str = s as? String { return CBUUID(string: str) }
                    if let num = s as? Int { return CBUUID(string: String(format: "%04X", num)) }
                    return nil
                }
            }
            if !uuids.isEmpty { serviceUUIDs = uuids }
        }

        scanCallbackId = cbId
        discoveredPeripherals = [:]
        centralManager.scanForPeripherals(withServices: serviceUUIDs,
                                          options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])

        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.showDevicePicker(cbId)
        }
    }

    private func showDevicePicker(_ cbId: String) {
        guard scanCallbackId == cbId else { return }
        centralManager.stopScan()
        scanCallbackId = nil

        let alert = UIAlertController(title: "Choose a Bluetooth Device", message: nil, preferredStyle: .actionSheet)

        if discoveredPeripherals.isEmpty {
            alert.message = "No devices found nearby"
        } else {
            for (uuid, peripheral) in discoveredPeripherals {
                let name = peripheral.name ?? "Unknown (\(uuid.prefix(8)))"
                alert.addAction(UIAlertAction(title: name, style: .default) { [weak self] _ in
                    let safeName = name
                        .replacingOccurrences(of: "\\", with: "\\\\")
                        .replacingOccurrences(of: "\"", with: "\\\"")
                    self?.resolve(cbId, result: "{\"id\":\"\(uuid)\",\"name\":\"\(safeName)\"}")
                })
            }
        }

        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            self?.reject(cbId, "User cancelled device selection")
        })

        viewController?.present(alert, animated: true)
    }

    private func connect(_ cbId: String, _ body: [String: Any]) {
        guard let deviceId = body["deviceId"] as? String,
              let peripheral = discoveredPeripherals[deviceId] else {
            reject(cbId, "Device not found"); return
        }
        connectCallbacks[deviceId] = cbId
        centralManager.connect(peripheral, options: nil)
    }

    private func disconnect(_ body: [String: Any]) {
        guard let deviceId = body["deviceId"] as? String,
              let peripheral = discoveredPeripherals[deviceId] else { return }
        centralManager.cancelPeripheralConnection(peripheral)
    }

    private func getService(_ cbId: String, _ body: [String: Any], all: Bool) {
        guard let deviceId = body["deviceId"] as? String,
              let peripheral = discoveredPeripherals[deviceId] else {
            reject(cbId, "Device not found"); return
        }
        let uuidStr = body["uuid"] as? String
        let uuid: CBUUID? = uuidStr.map { CBUUID(string: $0) }
        let filter: [CBUUID]? = uuid.map { [$0] }
        serviceCallbacks[deviceId] = (id: cbId, uuid: uuid, all: all)
        peripheral.discoverServices(filter)
    }

    private func getCharacteristic(_ cbId: String, _ body: [String: Any], all: Bool) {
        guard let serviceId = body["serviceId"] as? String,
              let (peripheral, service) = serviceMap[serviceId] else {
            reject(cbId, "Service not found"); return
        }
        let uuidStr = body["uuid"] as? String
        let uuid: CBUUID? = uuidStr.map { CBUUID(string: $0) }
        let filter: [CBUUID]? = uuid.map { [$0] }
        charCallbacks[serviceId] = (id: cbId, uuid: uuid, all: all)
        peripheral.discoverCharacteristics(filter, for: service)
    }

    private func readValue(_ cbId: String, _ body: [String: Any]) {
        guard let charId = body["characteristicId"] as? String,
              let (peripheral, char) = charMap[charId] else {
            reject(cbId, "Characteristic not found"); return
        }
        readCallbacks[charId] = cbId
        peripheral.readValue(for: char)
    }

    private func writeValue(_ cbId: String, _ body: [String: Any], withResponse: Bool) {
        guard let charId = body["characteristicId"] as? String,
              let hexStr = body["value"] as? String,
              let (peripheral, char) = charMap[charId] else {
            reject(cbId, "Invalid parameters"); return
        }
        let data = hexToData(hexStr)
        if withResponse {
            writeCallbacks[charId] = cbId
            peripheral.writeValue(data, for: char, type: .withResponse)
        } else {
            peripheral.writeValue(data, for: char, type: .withoutResponse)
            resolve(cbId)
        }
    }

    private func setNotify(_ cbId: String, _ body: [String: Any], enabled: Bool) {
        guard let charId = body["characteristicId"] as? String,
              let (peripheral, char) = charMap[charId] else {
            reject(cbId, "Characteristic not found"); return
        }
        notifyCallbacks[charId] = cbId
        peripheral.setNotifyValue(enabled, for: char)
    }
}

// MARK: - CBCentralManagerDelegate

extension WebBLEBridge: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {}

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        discoveredPeripherals[peripheral.identifier.uuidString] = peripheral
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.delegate = self
        let uuid = peripheral.identifier.uuidString
        if let cbId = connectCallbacks.removeValue(forKey: uuid) {
            connectedCount += 1
            onConnectionStateChanged?(connectedCount > 0)
            resolve(cbId)
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let uuid = peripheral.identifier.uuidString
        if let cbId = connectCallbacks.removeValue(forKey: uuid) {
            reject(cbId, error?.localizedDescription ?? "Connection failed")
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let uuid = peripheral.identifier.uuidString
        serviceMap = serviceMap.filter { !$0.key.hasPrefix(uuid) }
        charMap    = charMap.filter    { !$0.key.hasPrefix(uuid) }
        connectedCount = max(0, connectedCount - 1)
        onConnectionStateChanged?(connectedCount > 0)
        webView?.evaluateJavaScript("window.__bleDeviceEvent('\(uuid)','gattserverdisconnected');")
    }
}

// MARK: - CBPeripheralDelegate

extension WebBLEBridge: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let deviceId = peripheral.identifier.uuidString
        guard let cb = serviceCallbacks.removeValue(forKey: deviceId) else { return }

        if let error { reject(cb.id, error.localizedDescription); return }
        guard let services = peripheral.services, !services.isEmpty else {
            reject(cb.id, "No services found"); return
        }

        if cb.all {
            var arr: [[String: String]] = []
            for svc in services {
                let sid = svcId(peripheral, svc)
                serviceMap[sid] = (peripheral, svc)
                arr.append(["id": sid, "uuid": expandUUID(svc.uuid)])
            }
            if let json = try? JSONSerialization.data(withJSONObject: arr),
               let str = String(data: json, encoding: .utf8) { resolve(cb.id, result: str) }
        } else {
            let svc = cb.uuid.flatMap { u in services.first { $0.uuid == u } } ?? services[0]
            let sid = svcId(peripheral, svc)
            serviceMap[sid] = (peripheral, svc)
            resolve(cb.id, result: "{\"id\":\"\(sid)\",\"uuid\":\"\(expandUUID(svc.uuid))\"}")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let sid = svcId(peripheral, service)
        guard let cb = charCallbacks.removeValue(forKey: sid) else { return }

        if let error { reject(cb.id, error.localizedDescription); return }
        guard let chars = service.characteristics, !chars.isEmpty else {
            reject(cb.id, "No characteristics found"); return
        }

        if cb.all {
            var arr: [[String: String]] = []
            for ch in chars {
                let cid = cId(peripheral, service, ch)
                charMap[cid] = (peripheral, ch)
                arr.append(["id": cid, "uuid": expandUUID(ch.uuid)])
            }
            if let json = try? JSONSerialization.data(withJSONObject: arr),
               let str = String(data: json, encoding: .utf8) { resolve(cb.id, result: str) }
        } else {
            let ch = cb.uuid.flatMap { u in chars.first { $0.uuid == u } } ?? chars[0]
            let cid = cId(peripheral, service, ch)
            charMap[cid] = (peripheral, ch)
            resolve(cb.id, result: "{\"id\":\"\(cid)\",\"uuid\":\"\(expandUUID(ch.uuid))\"}")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let service = characteristic.service else { return }
        let cid = cId(peripheral, service, characteristic)

        if let cbId = readCallbacks.removeValue(forKey: cid) {
            if let error { reject(cbId, error.localizedDescription) }
            else { resolve(cbId, result: "\"\((characteristic.value ?? Data()).map { String(format: "%02x", $0) }.joined())\"") }
        } else if let data = characteristic.value {
            sendNotification(charId: cid, data: data)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let service = characteristic.service else { return }
        let cid = cId(peripheral, service, characteristic)
        if let cbId = writeCallbacks.removeValue(forKey: cid) {
            if let error { reject(cbId, error.localizedDescription) } else { resolve(cbId) }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard let service = characteristic.service else { return }
        let cid = cId(peripheral, service, characteristic)
        if let cbId = notifyCallbacks.removeValue(forKey: cid) {
            if let error { reject(cbId, error.localizedDescription) } else { resolve(cbId) }
        }
    }
}

// MARK: - JS Polyfill

extension WebBLEBridge {
    static let jsPolyfill = """
    (function() {
        'use strict';
        if (navigator.bluetooth) return;
        var cbs = {}, n = 0;
        function call(action, params) {
            return new Promise(function(res, rej) {
                var id = 'b' + (++n);
                cbs[id] = [res, rej];
                var msg = Object.assign({ action: action, callbackId: id }, params);
                window.webkit.messageHandlers.bleBridge.postMessage(msg);
            });
        }
        window.__bleResolve = function(id, result, err) {
            var cb = cbs[id]; if (!cb) return; delete cbs[id];
            err ? cb[1](new Error(err)) : cb[0](result);
        };
        var notifyListeners = {};
        window.__bleNotify = function(id, hex) {
            var ls = notifyListeners[id]; if (!ls || !ls.length) return;
            var pairs = hex.match(/../g) || [];
            var buf = new Uint8Array(pairs.map(function(h) { return parseInt(h, 16); })).buffer;
            var dv = new DataView(buf);
            ls.forEach(function(fn) { fn({ target: { value: dv } }); });
        };
        function toHex(value) {
            return Array.from(new Uint8Array(value)).map(function(b) {
                return b.toString(16).padStart(2, '0');
            }).join('');
        }
        function hexToDataView(hex) {
            var pairs = hex.match(/../g) || [];
            return new DataView(new Uint8Array(pairs.map(function(h) { return parseInt(h, 16); })).buffer);
        }
        function Char(id, uuid) {
            this._id = id; this.uuid = uuid; this.value = null; this._listeners = {};
        }
        Char.prototype.readValue = function() {
            var self = this;
            return call('readValue', { characteristicId: this._id }).then(function(hex) {
                return (self.value = hexToDataView(hex || ''));
            });
        };
        Char.prototype.writeValue = function(v) {
            return call('writeValue', { characteristicId: this._id, value: toHex(v) });
        };
        Char.prototype.writeValueWithResponse = Char.prototype.writeValue;
        Char.prototype.writeValueWithoutResponse = function(v) {
            return call('writeValueWithoutResponse', { characteristicId: this._id, value: toHex(v) });
        };
        Char.prototype.startNotifications = function() {
            var self = this;
            return call('startNotifications', { characteristicId: this._id }).then(function() { return self; });
        };
        Char.prototype.stopNotifications = function() {
            var self = this;
            return call('stopNotifications', { characteristicId: this._id }).then(function() { return self; });
        };
        Char.prototype.addEventListener = function(type, fn) {
            if (type === 'characteristicvaluechanged') {
                if (!notifyListeners[this._id]) notifyListeners[this._id] = [];
                notifyListeners[this._id].push(fn);
            }
        };
        Char.prototype.removeEventListener = function(type, fn) {
            if (type === 'characteristicvaluechanged' && notifyListeners[this._id]) {
                notifyListeners[this._id] = notifyListeners[this._id].filter(function(f) { return f !== fn; });
            }
        };
        function Svc(id, uuid, device) { this._id = id; this.uuid = uuid; this.device = device; }
        Svc.prototype.getCharacteristic = function(u) {
            return call('getCharacteristic', { serviceId: this._id, uuid: String(u) })
                .then(function(r) { return new Char(r.id, r.uuid); });
        };
        Svc.prototype.getCharacteristics = function(u) {
            return call('getCharacteristics', { serviceId: this._id, uuid: u ? String(u) : null })
                .then(function(a) { return a.map(function(r) { return new Char(r.id, r.uuid); }); });
        };
        function Server(device) { this.device = device; this.connected = false; }
        Server.prototype.connect = function() {
            var self = this;
            return call('connect', { deviceId: this.device.id }).then(function() {
                self.connected = true; return self;
            });
        };
        Server.prototype.disconnect = function() {
            this.connected = false;
            window.webkit.messageHandlers.bleBridge.postMessage({ action: 'disconnect', deviceId: this.device.id });
        };
        Server.prototype.getPrimaryService = function(u) {
            var dev = this.device;
            return call('getPrimaryService', { deviceId: dev.id, uuid: String(u) })
                .then(function(r) { return new Svc(r.id, r.uuid, dev); });
        };
        Server.prototype.getPrimaryServices = function(u) {
            var dev = this.device;
            return call('getPrimaryServices', { deviceId: dev.id, uuid: u ? String(u) : null })
                .then(function(a) { return a.map(function(r) { return new Svc(r.id, r.uuid, dev); }); });
        };
        var deviceListeners = {};
        window.__bleDeviceEvent = function(deviceId, eventType) {
            var ls = deviceListeners[deviceId] && deviceListeners[deviceId][eventType];
            if (!ls) return;
            ls.forEach(function(fn) { fn({ type: eventType }); });
        };
        function Device(id, name) { this.id = id; this.name = name || null; this.gatt = new Server(this); }
        Device.prototype.addEventListener = function(type, fn) {
            if (!deviceListeners[this.id]) deviceListeners[this.id] = {};
            if (!deviceListeners[this.id][type]) deviceListeners[this.id][type] = [];
            deviceListeners[this.id][type].push(fn);
        };
        Device.prototype.removeEventListener = function(type, fn) {
            if (deviceListeners[this.id] && deviceListeners[this.id][type]) {
                deviceListeners[this.id][type] = deviceListeners[this.id][type].filter(function(f) { return f !== fn; });
            }
        };
        Object.defineProperty(navigator, 'bluetooth', {
            value: {
                requestDevice: function(o) {
                    return call('requestDevice', { options: JSON.stringify(o || {}) })
                        .then(function(r) { return new Device(r.id, r.name); });
                },
                getAvailability: function() { return Promise.resolve(true); }
            },
            configurable: false, writable: false
        });
    })();
    """
}
