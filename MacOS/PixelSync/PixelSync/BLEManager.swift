import Foundation
import CoreBluetooth
import Combine
import UserNotifications
import AppKit
import UniformTypeIdentifiers
import SystemConfiguration
import IOKit.ps
import os

class BLEManager: NSObject, ObservableObject, CBCentralManagerDelegate, UNUserNotificationCenterDelegate {
    var centralManager: CBCentralManager!
    var pixelPeripheral: CBPeripheral?
    
    // UUID del protocollo: quelli pubblici del repository, sostituibili senza toccare il codice con un
    // LocalUUIDs.plist (escluso da git) nella cartella PixelSync, chiavi service/telemetry/notifications/command.
    // Devono coincidere con ble_uuids.properties dell'app Android.
    private static let localUUIDs: [String: String] = {
        guard let url = Bundle.main.url(forResource: "LocalUUIDs", withExtension: "plist"),
              let values = NSDictionary(contentsOf: url) as? [String: String] else { return [:] }
        print("MacSync: UUID BLE personalizzati caricati da LocalUUIDs.plist")
        return values
    }()

    let serviceUUID = CBUUID(string: BLEManager.localUUIDs["service"] ?? "58DF214B-9942-45A5-BAF9-7B24F5D0232C")
    let telemetryUUID = CBUUID(string: BLEManager.localUUIDs["telemetry"] ?? "CEFB6548-6C8A-4D25-A086-C8A69D3F6625")
    let notificationsUUID = CBUUID(string: BLEManager.localUUIDs["notifications"] ?? "6E6C9609-9FFA-42E2-A882-B0C4398D58DE")
    let commandUUID = CBUUID(string: BLEManager.localUUIDs["command"] ?? "586B06E6-CCC5-44B8-BFD9-5D2514A67842")
    
    var commandCharacteristic: CBCharacteristic?

    private let androidCategoryID = "ANDROID_NOTIFICATION"
    // Ogni combinazione di pulsanti Android è una categoria macOS, registrata la prima volta che compare
    private var registeredCategories: [String: UNNotificationCategory] = [:]
    private var categoriesNeedRefresh = false
    // Un comando sul canale Bluetooth non può superare 512 byte (limite di un attributo GATT)
    private let maxCommandBytes = 512
    // Pulsante in viaggio verso il telefono: se la scrittura fallisce lo segnaliamo e il testo non va perso
    private var actionInFlight = false
    private var pendingReplyText: String?

    // --- BATTERIA DEL MAC SUL TELEFONO ---
    // macOS avvisa solo quando l'alimentazione cambia (nessun controllo periodico, nessun consumo)
    private var powerSourceNotification: CFRunLoopSource?
    // Ultimo comando MAC_BATTERY inviato: si rimanda solo se cambia davvero
    private var lastSentBattery: String?
    // Batteria da inviare appena finisce il pulsante in viaggio (stesso canale comandi)
    private var batterySendPending = false
    // Quando è stato attaccato l'alimentatore: nei primi 60 s macOS sta ancora negoziando la potenza,
    // quindi "attaccato ma non in carica" vale come in carica (fulmine, come Android). nil = a batteria.
    private var pluggedInAt: Date?
    private var powerTrackingStarted = false
    private var heldRecheckScheduled = false

    // --- MAC IN STOP ---
    // Vero da willSleep a didWake. I risvegli brevi di macOS (Power Nap, manutenzione) non mandano né l'uno
    // né l'altro: per PixelSync il Mac resta "in stop" dalla chiusura alla riapertura e non si ricollega.
    // Un collegamento rimasto aperto farebbe svegliare il Mac a ogni dato del telefono.
    private(set) var systemAsleep = false
    // Collegamento breve durante un risveglio breve: o solo per chiudere un link rimasto aperto,
    // o per mandare la batteria (al massimo una volta l'ora e solo se è cambiata)
    private var shortLinkPeripheral: CBPeripheral?
    // Comando MAC_BATTERY da mandare; nil = collegamento solo da chiudere
    private var shortLinkBatteryCommand: String?
    private var shortLinkToken = 0
    // Ultimo invio della batteria a Mac in stop (o momento della chiusura): base per "una volta l'ora"
    private var lastSleepBatteryAt = Date.distantPast
    private let sleepBatteryInterval: TimeInterval = 3600
    private let sleepLog = Logger(subsystem: "it.luigi.pixelsyncmac", category: "stop")

    // --- BANNER DOPO LA SINCRONIZZAZIONE A FREDDO ---
    // Notifiche già mostrate prima di svuotare il Centro Notifiche (ID → titolo␟testo): se tornano identiche
    // nello snapshot rientrano in silenzio. Ogni voce vale una volta e l'elenco scade dopo 30 s.
    private var alreadyShown: [String: String] = [:]
    private var alreadyShownExpiry: DispatchWorkItem?

    var connectionAttempts = 0
    
    // --- DIZIONARIO DINAMICO DELLE APP ---
    var appMap: [String: String] = [:]
    
    // 🚀 Variabile per il nome del dispositivo Android
    @Published var deviceName: String = "Telefono"
    
    @Published var isSwitchedOn = false
    @Published var connectionStatus = "Disconnesso"
    @Published var batteryLevel: String = "--%"
    @Published var isCharging: Bool = false
    @Published var networkType: String = "---"
    @Published var signalStrength: Int = 0
    @Published var isWifi: Bool = false
    // Si cambia solo con setRemoteHotspot(enable:), mai scrivendolo direttamente dalla UI
    @Published private(set) var isHotspotActive: Bool = false

    // Dopo un comando hotspot il telefono impiega qualche secondo ad applicarlo:
    // nel frattempo la telemetria riporta ancora il vecchio stato e non deve sovrascrivere il toggle
    private var pendingHotspotState: Bool?
    private var pendingHotspotDeadline = Date.distantPast
    // Ultimo stato riportato dal telefono, da applicare quando scade l'attesa del comando
    private var lastReportedHotspot: Bool?

    // --- TELEFONO FIDATO ---
    // Dopo il primo abbinamento riuscito ci colleghiamo solo a quel telefono, non a chiunque pubblicizzi il nostro UUID
    private let trustedPeripheralKey = "trustedPeripheralID"
    @Published private(set) var hasTrustedPhone = false

    private var trustedPeripheralID: UUID? {
        get { UserDefaults.standard.string(forKey: trustedPeripheralKey).flatMap(UUID.init(uuidString:)) }
        set {
            UserDefaults.standard.set(newValue?.uuidString, forKey: trustedPeripheralKey)
            hasTrustedPhone = newValue != nil
        }
    }

    // Calcolo del percorso del file JSON nella cartella Documenti
    var configURL: URL? {
        let fileManager = FileManager.default
        guard let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let folderURL = documentsURL.appendingPathComponent("MacSync", isDirectory: true)
        
        // Se la cartella MacSync in Documenti non esiste, la creiamo
        if !fileManager.fileExists(atPath: folderURL.path) {
            try? fileManager.createDirectory(at: folderURL, withIntermediateDirectories: true, attributes: nil)
        }
        return folderURL.appendingPathComponent("app_mappings.json")
    }

    override init() {
        super.init()
        hasTrustedPhone = trustedPeripheralID != nil
        centralManager = CBCentralManager(delegate: self, queue: nil)
        
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            print("MacSync: Permessi notifiche macOS concessi: \(granted)")
        }
        
        UNUserNotificationCenter.current().delegate = self

        // Senza customDismissAction macOS non avvisa l'app quando l'utente chiude una notifica con la X
        let androidCategory = UNNotificationCategory(identifier: androidCategoryID, actions: [], intentIdentifiers: [], options: [.customDismissAction])
        registeredCategories[androidCategoryID] = androidCategory
        UNUserNotificationCenter.current().setNotificationCategories([androidCategory])

        // Carichiamo la mappa delle app dal file esterno JSON
        loadAppMap()
        
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(macDidSleep), name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(macDidWake), name: NSWorkspace.didWakeNotification, object: nil)

        startPowerSourceMonitoring()
    }

    // --- CARICAMENTO E SALVATAGGIO CONFIGURAZIONE ---
    func loadAppMap() {
        guard let url = configURL else { return }
        
        if FileManager.default.fileExists(atPath: url.path) {
            if let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
                self.appMap = decoded
                print("MacSync: Mappa app caricata correttamente da JSON: \(self.appMap)")
                return
            }
        }
        
        // Se il file non esiste ancora, creiamo un default iniziale con app comuni
        self.appMap = [
            "com.instagram.android": "Instagram",
            "com.discord": "Discord",
            "org.telegram.messenger": "Telegram"
        ]
        saveAppMap()
    }

    func saveAppMap() {
        guard let url = configURL else { return }
        if let data = try? JSONEncoder().encode(appMap) {
            try? data.write(to: url)
            print("MacSync: Configurazione JSON aggiornata in Documenti/MacSync/")
        }
    }

    @objc func macDidSleep() {
        print("MacSync: Coperchio chiuso o stop display. Sgancio il Bluetooth preventivamente.")
        sleepLog.notice("Mac in stop: collegamento chiuso, niente riconnessioni fino al risveglio")
        systemAsleep = true
        // La batteria il telefono ce l'ha già: il primo aggiornamento a Mac chiuso non prima di un'ora
        lastSleepBatteryAt = Date()
        if let peripheral = pixelPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        centralManager.stopScan()
    }

    @objc func macDidWake() {
        print("MacSync: Sistema sveglio. Riavvio motore Bluetooth pulito.")
        sleepLog.notice("Risveglio vero: riconnessione")
        systemAsleep = false
        // Un collegamento breve ancora aperto lo chiude il riavvio del Bluetooth qui sotto
        shortLinkPeripheral = nil
        shortLinkBatteryCommand = nil

        DispatchQueue.main.async {
            self.connectionStatus = "Risveglio..."
            self.batteryLevel = "--%"
            self.isCharging = false
            self.networkType = "---"
            self.signalStrength = 0
            self.isWifi = false
            self.isHotspotActive = false
        }

        // Diamo 4 secondi al Mac per riattivare i driver hardware
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
            self.forceRestartBluetooth()
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            isSwitchedOn = true
            // Nei risvegli brevi macOS riaccende il Bluetooth per PixelSync: niente riconnessione completa
            if systemAsleep {
                connectionStatus = "Mac in stop"
                handleBluetoothOnWhileAsleep()
                return
            }
            connectionStatus = "Scansione..."
            
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.startScanningOrReconnect()
            }
        } else {
            isSwitchedOn = false
            connectionStatus = systemAsleep ? "Mac in stop" : "Bluetooth OFF"
            // Fine del risveglio breve: un collegamento breve non concluso si chiude al prossimo risveglio
            shortLinkPeripheral?.delegate = nil
            shortLinkPeripheral = nil
            shortLinkBatteryCommand = nil

            pixelPeripheral?.delegate = nil
            pixelPeripheral = nil
            commandCharacteristic = nil
            connectionAttempts = 0
            
            batteryLevel = "--%"
            isCharging = false
            networkType = "---"
            signalStrength = 0
            isWifi = false
            isHotspotActive = false
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        guard self.pixelPeripheral == nil, !systemAsleep else { return }
        if let trusted = trustedPeripheralID, peripheral.identifier != trusted { return }

        centralManager.stopScan()
        self.pixelPeripheral = peripheral
        self.pixelPeripheral?.delegate = self
        connectionStatus = "Connessione..."
        
        connectionAttempts += 1
        if connectionAttempts > 3 {
            print("MacSync: Loop di connessione rilevato! Eseguo Hard Reset interno...")
            forceRestartBluetooth()
            return
        }
        
        centralManager.connect(peripheral, options: nil)
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            guard let self = self else { return }
            if self.pixelPeripheral?.identifier == peripheral.identifier && peripheral.state != .connected {
                print("MacSync: Timeout connessione in scansione! Il Telefono non risponde.")
                self.centralManager.cancelPeripheralConnection(peripheral)
                self.connectionStatus = "Ricerca..."
                
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    if self.centralManager.state == .poweredOn {
                        self.startScanningOrReconnect()
                    }
                }
            }
        }
    }
    
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        if systemAsleep {
            shortLinkDidConnect(peripheral)
            return
        }
        connectionAttempts = 0
        connectionStatus = "Connesso al Pixel"
        peripheral.discoverServices([serviceUUID])
    }
    
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        print("MacSync: Dispositivo disconnesso. Ripristino stato e riavvio scansione.")
        if peripheral === shortLinkPeripheral {
            shortLinkPeripheral = nil
            shortLinkBatteryCommand = nil
        }

        DispatchQueue.main.async {
            self.connectionStatus = "Ricerca..."
            self.batteryLevel = "--%"
            self.isCharging = false
            self.networkType = "---"
            self.signalStrength = 0
            self.isWifi = false
            self.isHotspotActive = false
            
            self.centralManager.stopScan()
            
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                if self.centralManager.state == .poweredOn {
                    self.startScanningOrReconnect()
                }
            }
        }
    }
    
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        print("MacSync: Connessione fallita dal sistema.")
        if peripheral === shortLinkPeripheral {
            shortLinkPeripheral = nil
            shortLinkBatteryCommand = nil
        }
        DispatchQueue.main.async {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                if self.centralManager.state == .poweredOn {
                    self.startScanningOrReconnect()
                }
            }
        }
    }
    
    func setRemoteHotspot(enable: Bool) {
        guard let peripheral = pixelPeripheral, let characteristic = commandCharacteristic else {
            print("MacSync: Impossibile inviare il comando. Dispositivo o canale non pronto.")
            return
        }
        
        let commandString = enable ? "HOTSPOT_ON" : "HOTSPOT_OFF"
        if let data = commandString.data(using: .utf8) {
            peripheral.writeValue(data, for: characteristic, type: .withResponse)
            print("MacSync: Inviato comando -> \(commandString)")

            DispatchQueue.main.async {
                self.isHotspotActive = enable
                self.pendingHotspotState = enable
                self.pendingHotspotDeadline = Date().addingTimeInterval(8)
            }
        }
    }

    private func applyReportedHotspotState(_ reported: Bool) {
        lastReportedHotspot = reported
        if let pending = pendingHotspotState, Date() < pendingHotspotDeadline, reported != pending {
            // Il telefono non ha ancora applicato il comando: teniamo lo stato richiesto.
            // Alla scadenza applichiamo l'ultimo stato ricevuto, anche se nel frattempo non arriva altra telemetria
            // (es. hotspot cambiato dal telefono subito dopo un comando dal Mac).
            let delay = max(pendingHotspotDeadline.timeIntervalSinceNow, 0) + 0.1
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self, self.connectionStatus == "Connesso al Pixel",
                      let last = self.lastReportedHotspot else { return }
                self.applyReportedHotspotState(last)
            }
            return
        }
        pendingHotspotState = nil
        isHotspotActive = reported
    }

    func forgetTrustedPhone() {
        print("MacSync: Telefono fidato dimenticato. Il prossimo telefono abbinato diventerà quello fidato.")
        trustedPeripheralID = nil
        forceRestartBluetooth()
    }
    
    func startScanningOrReconnect() {
        // Mac in stop: si ricollega solo al risveglio vero (macDidWake), anche per i timer già in volo
        guard !systemAsleep else { return }
        if let peripheral = pixelPeripheral {
            if peripheral.state == .connected { return }
            if peripheral.state == .connecting { return }
            centralManager.cancelPeripheralConnection(peripheral)
            peripheral.delegate = nil
        }
        
        self.pixelPeripheral = nil
        self.commandCharacteristic = nil
        
        let systemConnected = centralManager.retrieveConnectedPeripherals(withServices: [serviceUUID])
        let trusted = trustedPeripheralID

        if let peripheral = systemConnected.first(where: { trusted == nil || $0.identifier == trusted }) {
            self.pixelPeripheral = peripheral
            self.pixelPeripheral?.delegate = self
            connectionStatus = "Connessione (Cache)..."
            
            connectionAttempts += 1
            if connectionAttempts > 3 {
                forceRestartBluetooth()
                return
            }
            
            centralManager.connect(peripheral, options: nil)
            
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                guard let self = self else { return }
                if self.pixelPeripheral?.identifier == peripheral.identifier && peripheral.state != .connected {
                    self.centralManager.cancelPeripheralConnection(peripheral)
                    self.connectionStatus = "Ricerca..."
                    
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        self.forceRestartBluetooth()
                    }
                }
            }
            
        } else {
            connectionStatus = "Ricerca..."
            centralManager.stopScan()
            centralManager.scanForPeripherals(withServices: [serviceUUID], options: nil)
            
            DispatchQueue.main.asyncAfter(deadline: .now() + 20.0) { [weak self] in
                guard let self = self else { return }
                if self.connectionStatus == "Ricerca..." && self.pixelPeripheral == nil {
                    self.forceRestartBluetooth()
                }
            }
        }
    }

    func forceRestartBluetooth() {
        guard !systemAsleep else { return }
        shortLinkPeripheral = nil
        shortLinkBatteryCommand = nil
        if let peripheral = pixelPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
            peripheral.delegate = nil
        }
        centralManager.stopScan()
        
        self.pixelPeripheral = nil
        self.commandCharacteristic = nil
        self.connectionAttempts = 0
        
        DispatchQueue.main.async {
            self.connectionStatus = "Riavvio in corso..."
            self.batteryLevel = "--%"
            self.isCharging = false
            self.networkType = "---"
            self.signalStrength = 0
            self.isWifi = false
            self.isHotspotActive = false
        }
        
        centralManager.delegate = nil
        centralManager = CBCentralManager(delegate: self, queue: nil)
    }
}

// MARK: - Gestione Telemetria e Notifiche (Dati in Ingresso)
extension BLEManager: CBPeripheralDelegate {
    
    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        for service in invalidatedServices {
            if service.uuid == serviceUUID {
                centralManager.cancelPeripheralConnection(peripheral)
                break
            }
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services else { return }
        for service in services where service.uuid == serviceUUID {
            // Collegamento breve a Mac in stop: solo telemetria (per risultare collegato sul telefono) e comandi
            if peripheral === shortLinkPeripheral {
                peripheral.discoverCharacteristics([telemetryUUID, commandUUID], for: service)
                continue
            }
            // 🚀 Rimosso macStateUUID dalla richiesta di scoperta
            peripheral.discoverCharacteristics([telemetryUUID, notificationsUUID, commandUUID], for: service)
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let characteristics = service.characteristics else { return }
        if peripheral === shortLinkPeripheral {
            shortLinkDidDiscover(peripheral, characteristics: characteristics)
            return
        }
        for characteristic in characteristics {
            if characteristic.uuid == telemetryUUID {
                peripheral.readValue(for: characteristic)
                peripheral.setNotifyValue(true, for: characteristic)
            }
            if characteristic.uuid == notificationsUUID {
                peripheral.setNotifyValue(true, for: characteristic)
            }
            if characteristic.uuid == commandUUID {
                self.commandCharacteristic = characteristic

                // --- FIX: SYNC A FREDDO (Reconnection Sync) ---
                // Prima di svuotare il Centro Notifiche ci segniamo cosa era già mostrato: nello snapshot
                // le notifiche identiche rientrano in silenzio, il banner resta per quelle nuove o cambiate
                let center = UNUserNotificationCenter.current()
                center.getDeliveredNotifications { delivered in
                    DispatchQueue.main.async {
                        self.rememberShownNotifications(delivered)
                        center.removeAllDeliveredNotifications()
                        print("MacSync: Centro notifiche Mac svuotato per la sincronizzazione.")
                        guard peripheral.state == .connected, self.commandCharacteristic === characteristic else { return }
                        self.startColdSync(peripheral, characteristic: characteristic)
                    }
                }
            }
        }
    }

    private func rememberShownNotifications(_ delivered: [UNNotification]) {
        alreadyShown = [:]
        for notification in delivered {
            let content = notification.request.content
            guard content.userInfo["notifId"] != nil else { continue }
            alreadyShown[notification.request.identifier] = content.title + "\u{001F}" + content.body
        }
        alreadyShownExpiry?.cancel()
        let expiry = DispatchWorkItem { [weak self] in self?.alreadyShown = [:] }
        alreadyShownExpiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: expiry)
    }

    private func startColdSync(_ peripheral: CBPeripheral, characteristic: CBCharacteristic) {
        // L'MTU vero del collegamento, prima di SYNC_REQ: Android non sempre lo comunica a MacSync
        // e senza questo il telefono taglierebbe ogni pacchetto a 20 byte (notifiche e batteria scartate)
        let mtu = peripheral.maximumWriteValueLength(for: .withoutResponse) + 3
        if let data = "MTU\u{001F}\(mtu)".data(using: .utf8) {
            peripheral.writeValue(data, for: characteristic, type: .withResponse)
            print("MacSync: MTU \(mtu) comunicato ad Android.")
        }

        let syncCommand = "SYNC_REQ"
        if let data = syncCommand.data(using: .utf8) {
            peripheral.writeValue(data, for: characteristic, type: .withResponse)
            print("MacSync: Comando SYNC_REQ inviato ad Android.")
        }

        // Il nome vero del Mac: Android lo mostra nell'app e, se il Mac è associato, nell'elenco Bluetooth
        if let computerName = SCDynamicStoreCopyComputerName(nil, nil) as String?,
           let data = "MAC_NAME\u{001F}\(computerName.prefix(100))".data(using: .utf8) {
            peripheral.writeValue(data, for: characteristic, type: .withResponse)
        }

        // Batteria del Mac: subito alla connessione, poi solo quando cambia
        sendMacBattery(force: true)
    }
    
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            // Es. abbinamento rifiutato: Android risponde "Insufficient Authentication"
            print("MacSync: Errore lettura \(characteristic.uuid): \(error.localizedDescription)")
            return
        }

        if characteristic.uuid == telemetryUUID, let data = characteristic.value {
            // Le caratteristiche Android sono cifrate: se la lettura riesce il telefono è abbinato, lo memorizziamo come fidato
            if trustedPeripheralID == nil {
                trustedPeripheralID = peripheral.identifier
                print("MacSync: Telefono fidato memorizzato (\(peripheral.identifier))")
            }

            // decoding:as: sostituisce eventuali byte UTF-8 non validi invece di scartare l'intero pacchetto
            let payload = String(decoding: data, as: UTF8.self)
            let parts = payload.components(separatedBy: "\u{001F}")

            DispatchQueue.main.async {
                // 🚀 Gestisce correttamente il nome dispositivo inviato da Android
                if parts.count >= 7 {
                    self.batteryLevel = "\(parts[0])%"
                    self.isCharging = (parts[1] == "true")
                    self.networkType = parts[2]
                    self.signalStrength = Int(parts[3]) ?? 0
                    self.isWifi = (parts[4] == "true")
                    self.applyReportedHotspotState(parts[5] == "true")
                    self.deviceName = parts[6]
                }
            }
        }

        // A Mac in stop le notifiche non si mostrano: arrivano con la sincronizzazione alla riapertura
        if characteristic.uuid == notificationsUUID, !systemAsleep {
            if let data = characteristic.value {
                let payload = String(decoding: data, as: UTF8.self)
                let parts = payload.components(separatedBy: "\u{001F}")
                guard !parts.isEmpty else { return }
                
                let action = parts[0]
                
                // POST␟ID␟Package␟Pulsanti␟Titolo␟Testo (con banner)
                // UPDATE con gli stessi campi: aggiornamento silenzioso, es. la notifica con la tua risposta
                if (action == "POST" || action == "UPDATE") && parts.count >= 6 {
                    let notifId = parts[1]
                    let bundleId = parts[2]
                    let actionsField = parts[3]
                    let title = parts[4]
                    let body = parts[5]

                    let content = UNMutableNotificationContent()
                    content.title = title
                    content.body = body
                    // Già mostrata prima della sincronizzazione a freddo e identica: rientra senza banner
                    var alreadySeen = false
                    if action == "POST", let shown = alreadyShown.removeValue(forKey: notifId) {
                        alreadySeen = shown == title + "\u{001F}" + body
                    }
                    if action == "UPDATE" || alreadySeen {
                        // Sostituisce la notifica esistente solo nel Centro Notifiche: niente banner, niente suono
                        content.interruptionLevel = .passive
                    } else {
                        content.sound = UNNotificationSound.default
                    }
                    content.categoryIdentifier = categoryIdentifier(forActions: actionsField)

                    content.userInfo = [
                        "androidPackage": bundleId,
                        "notifId": notifId
                    ]
                    
                    let fileManager = FileManager.default
                    if let picturesURL = fileManager.urls(for: .picturesDirectory, in: .userDomainMask).first {
                        let iconsFolderURL = picturesURL.appendingPathComponent("MacSyncIcons", isDirectory: true)
                        let iconFileURL = iconsFolderURL.appendingPathComponent("\(bundleId).png")
                        if fileManager.fileExists(atPath: iconFileURL.path) {
                            do {
                                let attachment = try UNNotificationAttachment(identifier: bundleId, url: iconFileURL, options: nil)
                                content.attachments = [attachment]
                            } catch { }
                        }
                    }
                    
                    let request = UNNotificationRequest(identifier: notifId, content: content, trigger: nil)
                    deliver(request)

                } else if action == "REMOVE" && parts.count >= 2 {
                    let notifId = parts[1]
                    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [notifId])
                    print("MacSync: Rimossa notifica dal Mac (ID: \(notifId))")
                }
            }
        }
    }
}

extension BLEManager {
    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if peripheral === shortLinkPeripheral {
            shortLinkDidWrite(peripheral, error: error)
            return
        }
        guard characteristic.uuid == commandUUID, actionInFlight else { return }
        actionInFlight = false
        let replyText = pendingReplyText
        pendingReplyText = nil

        if let error = error {
            print("MacSync: Invio pulsante fallito: \(error.localizedDescription)")
            reportUnsentAction(replyText: replyText, reason: "Il telefono non ha accettato il comando.")
        }

        // La batteria cambiata mentre il pulsante viaggiava parte adesso
        if batterySendPending {
            batterySendPending = false
            sendMacBattery(force: true)
        }
    }
}

// MARK: - Mac in stop: niente riconnessioni, solo collegamenti brevi
extension BLEManager {

    // Risveglio breve (macOS riaccende il Bluetooth per PixelSync): chiude un collegamento rimasto aperto
    // nel chip e, se è il momento, manda la batteria. Mai la sincronizzazione completa.
    func handleBluetoothOnWhileAsleep() {
        guard shortLinkPeripheral == nil else { return }
        let trusted = trustedPeripheralID
        let lingering = centralManager.retrieveConnectedPeripherals(withServices: [serviceUUID])
            .first { trusted == nil || $0.identifier == trusted }
        let batteryCommand = trusted == nil ? nil : sleepBatteryCommandIfDue()

        let phone: CBPeripheral
        if let lingering = lingering {
            phone = lingering
        } else if batteryCommand != nil, let trusted = trusted,
                  let known = centralManager.retrievePeripherals(withIdentifiers: [trusted]).first {
            phone = known
        } else {
            return
        }

        shortLinkToken += 1
        let token = shortLinkToken
        shortLinkPeripheral = phone
        shortLinkBatteryCommand = batteryCommand
        phone.delegate = self
        if batteryCommand != nil {
            sleepLog.notice("Mac in stop: collegamento breve per la batteria")
        } else {
            sleepLog.notice("Mac in stop: chiudo un collegamento rimasto aperto")
        }
        // Il collegamento passa dalla nostra app anche se è già aperto nel chip: solo così possiamo chiuderlo
        centralManager.connect(phone, options: nil)

        // Se non si conclude in 5 s si chiude; si riprova al prossimo risveglio breve
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self = self, self.shortLinkToken == token, self.shortLinkPeripheral != nil else { return }
            self.sleepLog.notice("Mac in stop: collegamento breve non concluso in 5 s, chiuso")
            self.endShortLink()
        }
    }

    // Al massimo una volta l'ora e solo se percentuale o stato sono cambiati dall'ultimo invio
    private func sleepBatteryCommandIfDue() -> String? {
        guard Date().timeIntervalSince(lastSleepBatteryAt) >= sleepBatteryInterval,
              let reading = readMacBattery() else { return nil }
        let command = "MAC_BATTERY\u{001F}\(reading.level)\u{001F}\(displayedState(for: reading))"
        return command == lastSentBattery ? nil : command
    }

    func shortLinkDidConnect(_ peripheral: CBPeripheral) {
        // Connessione non chiesta (es. richiesta rimasta in sospeso da prima dello stop): si chiude
        guard peripheral === shortLinkPeripheral else {
            centralManager.cancelPeripheralConnection(peripheral)
            return
        }
        guard shortLinkBatteryCommand != nil else {
            endShortLink()
            return
        }
        peripheral.discoverServices([serviceUUID])
    }

    func shortLinkDidDiscover(_ peripheral: CBPeripheral, characteristics: [CBCharacteristic]) {
        guard let telemetry = characteristics.first(where: { $0.uuid == telemetryUUID }),
              characteristics.contains(where: { $0.uuid == commandUUID }) else {
            endShortLink()
            return
        }
        // Il telefono considera collegato il Mac solo dopo l'iscrizione: così alla chiusura aggiorna l'orario
        peripheral.setNotifyValue(true, for: telemetry)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === shortLinkPeripheral, characteristic.uuid == telemetryUUID else { return }
        guard error == nil, let command = shortLinkBatteryCommand, let data = command.data(using: .utf8),
              let commandCharacteristic = characteristic.service?.characteristics?.first(where: { $0.uuid == commandUUID }) else {
            endShortLink()
            return
        }
        peripheral.writeValue(data, for: commandCharacteristic, type: .withResponse)
    }

    func shortLinkDidWrite(_ peripheral: CBPeripheral, error: Error?) {
        if error == nil, let command = shortLinkBatteryCommand {
            lastSentBattery = command
            lastSleepBatteryAt = Date()
            let fields = command.components(separatedBy: "\u{001F}")
            sleepLog.notice("Mac in stop: batteria inviata (\(fields.dropFirst().joined(separator: " "), privacy: .public))")
        }
        endShortLink()
    }

    func endShortLink() {
        guard let peripheral = shortLinkPeripheral else { return }
        shortLinkPeripheral = nil
        shortLinkBatteryCommand = nil
        centralManager.cancelPeripheralConnection(peripheral)
    }
}

// MARK: - Batteria del Mac sul telefono
extension BLEManager {

    // Stato inviato al telefono: 0 a batteria, 1 in carica (o carico, attaccato), 2 attaccato con la carica ferma
    // (ricarica ottimizzata, limite di carica, batteria troppo calda)
    private struct MacBatteryReading: Equatable {
        let level: Int
        let state: Int
    }

    func startPowerSourceMonitoring() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context = context else { return }
            Unmanaged<BLEManager>.fromOpaque(context).takeUnretainedValue().sendMacBattery()
        }, context)?.takeRetainedValue() else {
            print("MacSync: Avvisi dell'alimentazione non disponibili")
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        powerSourceNotification = source
    }

    private func readMacBattery() -> MacBatteryReading? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }

        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = description[kIOPSCurrentCapacityKey] as? Int,
                  let capacity = description[kIOPSMaxCapacityKey] as? Int, capacity > 0 else { continue }

            let level = min(100, max(0, Int((Double(current) * 100 / Double(capacity)).rounded())))
            let onPower = description[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
            let charging = description[kIOPSIsChargingKey] as? Bool ?? false
            let charged = description[kIOPSIsChargedKey] as? Bool ?? false

            let state: Int
            if !onPower {
                state = 0
            } else if charging || charged || level >= 100 {
                state = 1
            } else {
                state = 2
            }
            return MacBatteryReading(level: level, state: state)
        }
        return nil
    }

    // MAC_BATTERY␟percentuale␟stato. Senza force parte solo se è cambiato qualcosa dall'ultimo invio.
    func sendMacBattery(force: Bool = false) {
        guard let reading = readMacBattery() else { return }
        let state = displayedState(for: reading)
        let command = "MAC_BATTERY\u{001F}\(reading.level)\u{001F}\(state)"
        if !force && command == lastSentBattery { return }

        guard let peripheral = pixelPeripheral, let characteristic = commandCharacteristic,
              peripheral.state == .connected else { return }

        // Il canale comandi è quello dei pulsanti: se uno è in viaggio, la batteria parte appena finisce
        if actionInFlight {
            batterySendPending = true
            return
        }
        guard let data = command.data(using: .utf8) else { return }
        peripheral.writeValue(data, for: characteristic, type: .withResponse)
        lastSentBattery = command
    }

    // Appena attaccato l'alimentatore macOS impiega qualche secondo a iniziare la carica: per 60 s
    // "attaccato ma non in carica" si mostra come in carica (fulmine). Se dopo 60 s la carica è ancora
    // ferma, scudo. Se si ferma più tardi (es. all'80% con la ricarica ottimizzata), scudo subito.
    private func displayedState(for reading: MacBatteryReading) -> Int {
        if !powerTrackingStarted {
            // Già attaccato quando PixelSync parte: nessuna negoziazione in corso
            powerTrackingStarted = true
            pluggedInAt = reading.state == 0 ? nil : .distantPast
        } else if reading.state == 0 {
            pluggedInAt = nil
        } else if pluggedInAt == nil {
            pluggedInAt = Date()
        }

        guard reading.state == 2, let since = pluggedInAt else { return reading.state }
        let elapsed = Date().timeIntervalSince(since)
        if elapsed >= 60 { return 2 }

        // Nessun avviso arriva se nel frattempo non cambia niente: si ricontrolla allo scadere dei 60 s
        if !heldRecheckScheduled {
            heldRecheckScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + (60 - elapsed) + 1) {
                self.heldRecheckScheduled = false
                self.sendMacBattery()
            }
        }
        return 1
    }
}

// MARK: - Gestione Interazione Click ed Elusione Hardcoding
extension BLEManager {
    
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        
        let userInfo = response.notification.request.content.userInfo
        
        if let androidPackage = userInfo["androidPackage"] as? String,
           let notifId = userInfo["notifId"] as? String {

            // La X (o "Cancella") chiude solo la notifica; il clic apre anche l'app collegata
            if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
                print("MacSync: Click rilevato per pacchetto: \(androidPackage)")

                if let macAppName = appMap[androidPackage] {
                    launchMacApp(named: macAppName)
                } else {
                    print("MacSync: Pacchetto sconosciuto. Mostro il selettore di applicazioni...")
                    promptUserToSelectApp(for: androidPackage)
                }
                sendKillCommand(for: notifId)
            } else if response.actionIdentifier == UNNotificationDismissActionIdentifier {
                print("MacSync: Notifica chiusa sul Mac per pacchetto: \(androidPackage)")
                sendKillCommand(for: notifId)
            } else if response.actionIdentifier.hasPrefix("ACTION_"),
                      let actionIndex = Int(response.actionIdentifier.dropFirst("ACTION_".count)) {
                // Pulsante Android (Rispondi, Segna come letto...): lo preme il telefono, che poi aggiorna o chiude la notifica
                let replyText = (response as? UNTextInputNotificationResponse)?.userText
                DispatchQueue.main.async {
                    self.sendAction(index: actionIndex, replyText: replyText, for: notifId)
                }
                // Nessuna azione sulla notifica qui: sarà il telefono ad aggiornarla (UPDATE/POST) o a chiuderla (REMOVE).
                // Non riproporla mentre macOS sta ancora chiudendo il campo di risposta: blocca il Centro Notifiche.
            }
        }

        completionHandler()
    }

    // MARK: - Pulsanti delle notifiche

    // Restituisce (e registra se nuova) la categoria macOS con i pulsanti ricevuti da Android.
    // Formato del campo: pulsanti separati da \u{1E}, ognuno "indice\u{1D}tipo\u{1D}nome" (tipo: R risposta, D distruttivo, A azione)
    private func categoryIdentifier(forActions actionsField: String) -> String {
        guard !actionsField.isEmpty else { return androidCategoryID }

        let identifier = androidCategoryID + "|" + actionsField
            .replacingOccurrences(of: "\u{001E}", with: "|")
            .replacingOccurrences(of: "\u{001D}", with: ":")
        if registeredCategories[identifier] != nil { return identifier }

        let actions: [UNNotificationAction] = actionsField.components(separatedBy: "\u{001E}").compactMap { entry in
            let fields = entry.components(separatedBy: "\u{001D}")
            guard fields.count >= 3, let index = Int(fields[0]) else { return nil }
            let actionID = "ACTION_\(index)"
            switch fields[1] {
            case "R":
                return UNTextInputNotificationAction(identifier: actionID, title: fields[2], options: [],
                                                     textInputButtonTitle: "Invia", textInputPlaceholder: "Rispondi…")
            case "D":
                return UNNotificationAction(identifier: actionID, title: fields[2], options: [.destructive])
            default:
                return UNNotificationAction(identifier: actionID, title: fields[2], options: [])
            }
        }
        registeredCategories[identifier] = UNNotificationCategory(identifier: identifier, actions: actions,
                                                                  intentIdentifiers: [], options: [.customDismissAction])
        categoriesNeedRefresh = true
        return identifier
    }

    private func deliver(_ request: UNNotificationRequest) {
        let center = UNUserNotificationCenter.current()
        guard categoriesNeedRefresh else {
            center.add(request)
            return
        }
        categoriesNeedRefresh = false
        center.setNotificationCategories(Set(registeredCategories.values))
        // La registrazione è asincrona: aspettiamo che sia attiva, altrimenti la notifica comparirebbe senza pulsanti
        center.getNotificationCategories { _ in
            center.add(request)
        }
    }

    // ACTION␟ID␟indice pulsante[␟testo della risposta]
    private func sendAction(index: Int, replyText: String?, for notifId: String) {
        var command = "ACTION\u{001F}\(notifId)\u{001F}\(index)"
        if let replyText = replyText {
            command += "\u{001F}" + replyText.replacingOccurrences(of: "\u{001F}", with: " ")
        }

        guard let peripheral = pixelPeripheral, let characteristic = commandCharacteristic, peripheral.state == .connected else {
            reportUnsentAction(replyText: replyText, reason: "Il telefono non è collegato.")
            return
        }
        guard let data = command.data(using: .utf8), data.count <= maxCommandBytes else {
            reportUnsentAction(replyText: replyText, reason: "La risposta è troppo lunga (massimo circa 450 caratteri).")
            return
        }

        // Oltre l'MTU CoreBluetooth la spezza da solo in una scrittura lunga, che Android ricompone
        actionInFlight = true
        pendingReplyText = replyText
        peripheral.writeValue(data, for: characteristic, type: .withResponse)
        print("MacSync: Inviato pulsante \(index) per la notifica \(notifId)")
    }

    // Non perdiamo mai un testo scritto: lo copiamo negli appunti e avvisiamo con una notifica
    private func reportUnsentAction(replyText: String?, reason: String) {
        let content = UNMutableNotificationContent()
        content.title = "Azione non inviata al telefono"
        if let replyText = replyText, !replyText.isEmpty {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(replyText, forType: .string)
            content.body = reason + " Il testo è stato copiato negli appunti."
        } else {
            content.body = reason
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    private func sendKillCommand(for notifId: String) {
        let killCommand = "KILL\u{001F}\(notifId)"
        if let data = killCommand.data(using: .utf8),
           let peripheral = self.pixelPeripheral,
           let characteristic = self.commandCharacteristic {

            peripheral.writeValue(data, for: characteristic, type: .withResponse)
            print("MacSync: Inviato comando di Reverse Dismiss -> \(killCommand)")
        }
    }
    
    private func launchMacApp(named name: String) {
        print("MacSync: Avvio applicazione -> \(name)")
        let task = Process()
        task.launchPath = "/usr/bin/open"
        task.arguments = ["-a", name]
        try? task.run()
    }
    
    private func promptUserToSelectApp(for androidPackage: String) {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            
            let openPanel = NSOpenPanel()
            openPanel.title = "Seleziona l'app Mac da associare a \(androidPackage)"
            openPanel.prompt = "Associa applicazione"
            openPanel.showsHiddenFiles = false
            openPanel.canChooseDirectories = false
            openPanel.canCreateDirectories = false
            openPanel.allowsMultipleSelection = false
            openPanel.allowedContentTypes = [UTType.applicationBundle]
            openPanel.directoryURL = URL(fileURLWithPath: "/Applications")
            
            if openPanel.runModal() == .OK {
                if let url = openPanel.url {
                    let appName = url.deletingPathExtension().lastPathComponent
                    
                    self.appMap[androidPackage] = appName
                    self.saveAppMap()
                    
                    print("MacSync: Nuova associazione memorizzata: \(androidPackage) -> \(appName)")
                    
                    self.launchMacApp(named: appName)
                }
            }
        }
    }
    
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // Anche con il pannello di PixelSync aperto, le notifiche passive (aggiornamenti silenziosi) vanno solo nel Centro Notifiche
        if notification.request.content.interruptionLevel == .passive {
            completionHandler([.list])
        } else {
            completionHandler([.banner, .sound])
        }
    }
}
