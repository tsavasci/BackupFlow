
import AVFoundation
@preconcurrency import BackgroundTasks
import Combine
import Foundation
import Network
import Photos
import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

import UIKit

@MainActor
final class BackupScheduler: NSObject, ObservableObject, UNUserNotificationCenterDelegate {

    
    // MARK: - Singleton & Properties
    static let shared = BackupScheduler()
    
    // Shared ModelContainer - uygulamadan inject edilecek
    static var sharedModelContainer: ModelContainer?
    
    /// Sends and removes the app's local notifications.
    let notifier = BackupNotifier.shared

    var retryCount: [UUID: Int] = [:]
    
    private var lastScheduledTargetTime: [UUID: Date] = [:]
    
    var lastRunAtByTask: [UUID: Date] = [:]
    let minRunInterval: TimeInterval = 60 // en az 60 sn arayla çalıştır
    private var activeBackgroundTaskID: UUID?
    var backgroundExpirationTaskIDs: Set<UUID> = []
    
    @Published var isProcessing = false
    /// Task whose details a notification action asked to open; the dashboard presents it.
    @Published var requestedDetailTaskID: UUID?
    /// Task a reminder's "Start" action asked to run once the app is active.
    var pendingStartTaskID: UUID?
    /// Tasks with a run in progress. Several paths can start the same task at once
    /// (a notification action, checkMissedTimers, a timer); only the first one runs.
    var runningTaskIDs: Set<UUID> = []
    /// Tasks the user just started whose run hasn't begun yet. On a device that start
    /// goes through a continued processing task that launches a moment later;
    /// checkMissedTimers leaves these alone so that the run which can keep going in
    /// the background is the one that happens.
    var userStartedTaskIDs: [UUID: Date] = [:]
    private var isCheckingMissedTimers = false
    /// Tasks the user chose to start without Wi-Fi despite their Wi-Fi requirement, with
    /// when they confirmed. The run that follows consumes the entry.
    var wifiOverrideTaskIDs: [UUID: Date] = [:]
    /// A reminder's "Start" reached a task that needs Wi-Fi while there is none;
    /// the dashboard asks whether to start it anyway.
    @Published var wifiConfirmationTaskID: UUID?
    /// Watches for Wi-Fi so runs waiting for it start as soon as it is back.
    let wifiPathMonitor = NWPathMonitor()
    /// Latest state from `wifiPathMonitor`; nil until its first update.
    var isOnWiFi: Bool?
    /// How long a scheduled run may wait for Wi-Fi before it is skipped.
    let maxWiFiWait: TimeInterval = 6 * 60 * 60
    let wifiRetryInterval: TimeInterval = 15 * 60
    
    // Timers keyed by BackupTask.id
    @MainActor private var scheduledTimers: [UUID: Timer] = [:]
    
    lazy var userLocalDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "dd.MM.yyyy HH:mm:ss"
        f.timeZone = TimeZone.current  // Kullanıcının yerel saati
        f.locale = Locale.current       // Kullanıcının yerel ayarı
        return f
    }()
    
    let maxRetryAttempts = 3

    private let baseRetryDelay: TimeInterval = 300
    func jitteredDelay(for attempt: Int) -> TimeInterval {
        let jitter = Double.random(in: 0...0.3)
        return baseRetryDelay * pow(2.0, Double(attempt - 1)) * (1.0 + jitter)
    }
    
    private var lastBGSubmitAt: Date? = nil
    private var lastSubmitByIdentifier: [String: Date] = [:]
    
    // MARK: - Initialization
    override init() {
        super.init()
        setupNotifications()
        startWiFiMonitoring()
        debugLog("🔄 BackupFlow: BackupScheduler init tamamlandı (BGTask + Timer hibrit)")
        
        // Debug: Veritabanındaki tüm görevleri listele ve önceki oturumdan takılı kalmış durumları sıfırla
        if let container = Self.sharedModelContainer {
            let context = ModelContext(container)
            if let tasks = try? context.fetch(FetchDescriptor<BackupTask>()) {
                let recoveredCount = Self.reconcileStaleRunningStatuses(in: tasks)
                if recoveredCount > 0 {
                    try? context.save()
                    debugLog("🧹 BackupFlow: Önceki oturumdan takılı kalan \(recoveredCount) görev sıfırlandı")
                }
                debugLog("📋 BackupFlow: Veritabanında \(tasks.count) görev bulundu:")
                for (index, task) in tasks.enumerated() {
                    let statusText = task.isEnabled ? (task.isPaused ? "⏸️ Duraklatılmış" : "✅ Aktif") : "❌ Devre dışı"
                    let freqText: String = {
                        switch task.frequency {
                        case .manual: return "Manuel"
                        case .daily(let time): return "Günlük (\(time.timeString))"
                        case .weekly(let day, let time):
                            let dayNames = ["Pzr", "Pzt", "Sal", "Çrş", "Prş", "Cum", "Cts"]
                            let dayName = (1...dayNames.count).contains(day) ? dayNames[day - 1] : ""
                            return "Haftalık (\(dayName) \(time.timeString))"
                        case .monthly(let day, let time):
                            return "Aylık (\(day). gün \(time.timeString))"
                        case .intervalHours(let hours):
                            return "Her \(hours) saat"
                        }
                    }()
                    let nextRunText = task.nextRunTime.map { userLocalDateFormatter.string(from: $0) } ?? "Belirlenmedi"
                    debugLog("   \(index + 1). \(task.displayName)")
                    debugLog("      - Tür: \(task.backupType.displayName)")
                    debugLog("      - Durum: \(statusText)")
                    debugLog("      - Sıklık: \(freqText)")
                    debugLog("      - Sonraki çalışma: \(nextRunText)")
                }
            }
        }
    }
    
    static let interruptedWebDAVTaskIDsKey = "BackupFlow.InterruptedWebDAVTaskIDs"
    static let interruptedWebDAVAttemptsKey = "BackupFlow.InterruptedWebDAVAttempts"
    static let maxAutoResumeAttempts = 5

    static func recordInterruptedWebDAVTasks(_ ids: [UUID], defaults: UserDefaults = .standard) {
        guard !ids.isEmpty else { return }
        var pending = Set(defaults.stringArray(forKey: interruptedWebDAVTaskIDsKey) ?? [])
        var attempts = (defaults.dictionary(forKey: interruptedWebDAVAttemptsKey) as? [String: Int]) ?? [:]
        for id in ids {
            let key = id.uuidString
            let nextAttempt = (attempts[key] ?? 0) + 1
            if nextAttempt <= maxAutoResumeAttempts {
                attempts[key] = nextAttempt
                pending.insert(key)
            } else {
                pending.remove(key)
            }
        }
        defaults.set(Array(pending), forKey: interruptedWebDAVTaskIDsKey)
        defaults.set(attempts, forKey: interruptedWebDAVAttemptsKey)
    }

    static func pendingInterruptedWebDAVTaskIDs(defaults: UserDefaults = .standard) -> Set<UUID> {
        let raw = defaults.stringArray(forKey: interruptedWebDAVTaskIDsKey) ?? []
        return Set(raw.compactMap(UUID.init(uuidString:)))
    }

    @discardableResult
    static func consumeInterruptedWebDAVTaskID(_ id: UUID, defaults: UserDefaults = .standard) -> Bool {
        var pending = Set(defaults.stringArray(forKey: interruptedWebDAVTaskIDsKey) ?? [])
        let removed = pending.remove(id.uuidString) != nil
        if removed {
            defaults.set(Array(pending), forKey: interruptedWebDAVTaskIDsKey)
        }
        return removed
    }

    static func clearInterruptedWebDAVTask(_ id: UUID, defaults: UserDefaults = .standard) {
        let key = id.uuidString
        var pending = Set(defaults.stringArray(forKey: interruptedWebDAVTaskIDsKey) ?? [])
        pending.remove(key)
        defaults.set(Array(pending), forKey: interruptedWebDAVTaskIDsKey)

        var attempts = (defaults.dictionary(forKey: interruptedWebDAVAttemptsKey) as? [String: Int]) ?? [:]
        attempts.removeValue(forKey: key)
        defaults.set(attempts, forKey: interruptedWebDAVAttemptsKey)
    }

    func updateIdleTimerForActiveBackups() {
        UIApplication.shared.isIdleTimerDisabled = !runningTaskIDs.isEmpty
    }

    /// Resets tasks left in an in-progress state (`.preparing`, `.scanning`, `.uploading`)
    /// after an unexpected termination or app restart so the user can run or edit them again
    /// without having to delete and recreate the job. Interrupted WebDAV jobs are recorded
    /// so they can auto-resume when the app returns to foreground or wakes via BGProcessingTask.
    @discardableResult
    static func reconcileStaleRunningStatuses(
        in tasks: [BackupTask],
        excluding activeIDs: Set<UUID> = [],
        defaults: UserDefaults = .standard
    ) -> Int {
        var recovered = 0
        var interruptedWebDAV: [UUID] = []
        for task in tasks where !activeIDs.contains(task.id) {
            switch task.backupStatus {
            case .preparing, .scanning, .uploading:
                if (task.backupType == .webdav || task.backupType == .s3) && task.isEnabled && !task.isPaused {
                    interruptedWebDAV.append(task.id)
                }
                task.backupStatus = .idle
                task.progress = 0.0
                task.currentFile = nil
                recovered += 1
            case .idle, .completed, .failed, .cancelled:
                break
            }
        }
        if !interruptedWebDAV.isEmpty {
            recordInterruptedWebDAVTasks(interruptedWebDAV, defaults: defaults)
        }
        return recovered
    }

    /// Daha uzun ve ağ bağlantısı gerektiren işler için BGProcessing görevi planlar.
    public func scheduleProcessingTask() {
        let identifier = (Bundle.main.bundleIdentifier ?? "tamersavasci.BackupFlow") + ".processing"
        
        // Only schedule if there is at least one active (enabled and not paused) task
        if let container = Self.sharedModelContainer {
            let context = ModelContext(container)
            if let tasks = try? context.fetch(FetchDescriptor<BackupTask>()) {
                let hasAnyActive = tasks.contains { $0.isEnabled && !$0.isPaused }
                if !hasAnyActive {
                    debugLog("ℹ️ BGTaskScheduler: Etkin görev yok, processing planlanmadı")
                    return
                }
            }
        }

        // Respect user preference for external power requirement (default false)
        let requireExternal = UserDefaults.standard.bool(forKey: "RequireExternalPower")
        var earliestBeginDate: Date? = nil

        // earliestBeginDate'i doğrudan en yakın aktif görevin nextRunTime saatine kur;
        // yarıda kalan bir WebDAV görevi varsa 60 sn sonrasına uyandırma planla.
        let hasInterruptedWebDAV = !Self.pendingInterruptedWebDAVTaskIDs().isEmpty
        if let container = Self.sharedModelContainer {
            let context = ModelContext(container)
            if let tasks = try? context.fetch(FetchDescriptor<BackupTask>()) {
                let activeTasks = tasks.filter { $0.isEnabled && !$0.isPaused && $0.frequency != .manual }
                if let earliest = activeTasks.compactMap({ $0.nextRunTime }).sorted().first {
                    let now = Date()
                    earliestBeginDate = earliest < now ? now.addingTimeInterval(60) : earliest
                }
            }
        }
        if hasInterruptedWebDAV {
            let resumeDate = Date().addingTimeInterval(60)
            if let current = earliestBeginDate {
                earliestBeginDate = min(current, resumeDate)
            } else {
                earliestBeginDate = resumeDate
            }
        }
        
        let id = identifier
        BGTaskScheduler.shared.getPendingTaskRequests { requests in
            let pending = requests.first { $0.identifier == id }
            let hasPending = pending != nil
            let pendingBeginDate = pending?.earliestBeginDate
            Task { @MainActor in
                BackupScheduler.shared.handleProcessingPendingCheck(
                    hasPending: hasPending,
                    pendingBeginDate: pendingBeginDate,
                    identifier: id,
                    earliestBeginDate: earliestBeginDate,
                    requireExternal: requireExternal
                )
            }
        }
    }

    @MainActor
    private func handleProcessingPendingCheck(
        hasPending: Bool,
        pendingBeginDate: Date?,
        identifier: String,
        earliestBeginDate: Date?,
        requireExternal: Bool
    ) {
        if hasPending {
            // Keep the pending request unless a task now needs to run earlier than it
            // allows (e.g. its time was moved forward). Replacing it with a later date
            // would only push the next background run further out.
            guard let newDate = earliestBeginDate,
                  let pendingDate = pendingBeginDate,
                  newDate.addingTimeInterval(60) < pendingDate else {
                debugLog("ℹ️ BGTaskScheduler: Processing görevi zaten pending, yeniden planlama atlandı")
                return
            }
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            debugLog("🔁 BGTaskScheduler: Bekleyen processing görevi daha erken tarihe alınıyor: \(userLocalDateFormatter.string(from: pendingDate)) -> \(userLocalDateFormatter.string(from: newDate))")
        }
        
        if let last = lastSubmitByIdentifier[identifier], Date().timeIntervalSince(last) < 900 {
            debugLog("ℹ️ BGTaskScheduler: Son 15 dk içinde submit edilmiş ama pending yok; yeniden planlanıyor")
        }
        
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = requireExternal
        request.earliestBeginDate = earliestBeginDate
        
        do {
            try BGTaskScheduler.shared.submit(request)
            lastBGSubmitAt = Date()
            lastSubmitByIdentifier[identifier] = Date()
            if let d = request.earliestBeginDate {
                debugLog("✅ BGTaskScheduler: Processing görevi planlandı -> \(userLocalDateFormatter.string(from: d))")
            } else {
                debugLog("✅ BGTaskScheduler: Processing görevi planlandı (tarih yok)")
            }
        } catch {
            let nsError = error as NSError
            var reason = "bilinmeyen"
            if nsError.domain == "BGTaskSchedulerErrorDomain" {
                switch nsError.code {
                case 1: reason = "notPermitted (Background Modes veya identifier)"
                case 2: reason = "tooManyPendingTaskRequests"
                case 3: reason = "noSuchTaskRequest (identifier yanlış?)"
                default: break
                }
            }
            debugLog("❌ BGTaskScheduler: Processing planlanamadı (code=\(nsError.code) reason=\(reason)): \(error)")
        }
    }
    
    public func pauseTask(_ task: BackupTask) {
        cancelTimer(for: task.id)
        task.isPaused = true
        debugLog("⏸️ BackupFlow: Görev duraklatıldı: \(task.displayName)")
        // Kullanıcı bildirimi gönderme (gürültüyü azaltmak için kaldırıldı)

        // Ayrıca bekleyen zamanlanmış bildirimleri iptal et (çift bildirimi önlemek için)
        notifier.removeReminder(forTaskID: task.id)
        lastScheduledTargetTime[task.id] = nil
    }

    public func prepareTaskForDeletion(_ task: BackupTask) {
        guard task.isLiveInContext else { return }
        let taskID = task.id
        cancelTimer(for: taskID)
        if runningTaskIDs.contains(taskID) {
            switch task.backupType {
            case .ftp:
                FTPService.shared.cancelCurrentTask()
            case .sftp:
                SFTPService.shared.cancelCurrentTask()
            case .webdav:
                WebDAVService.shared.cancelCurrentTask()
            case .s3:
                S3Service.shared.cancelCurrentTask()
            }
        }
        notifier.removeReminder(forTaskID: taskID)
        notifier.removeDeliveredRunPrompts(forTaskID: taskID)
        lastScheduledTargetTime[taskID] = nil
        retryCount[taskID] = nil
        lastRunAtByTask[taskID] = nil
        userStartedTaskIDs[taskID] = nil
        wifiOverrideTaskIDs[taskID] = nil
        Self.clearInterruptedWebDAVTask(taskID)
        if pendingStartTaskID == taskID { pendingStartTaskID = nil }
        if requestedDetailTaskID == taskID { requestedDetailTaskID = nil }
        if wifiConfirmationTaskID == taskID { wifiConfirmationTaskID = nil }
    }
    
    public func resumeTask(_ task: BackupTask) {
        task.isPaused = false
        debugLog("▶️ BackupFlow: Görev devam ettirildi: \(task.displayName)")
        
        // Reschedule the task (bildirim gönderimi yok)
        Task {
            await scheduleTask(task)
        }
    }
    
    public func scheduleBackup(task: BackupTask) async throws {
        await scheduleTask(task)
    }
    
    /// Stops the run in progress. The schedule is left alone, so the task still runs next time.
    public func cancelCurrentTask(for task: BackupTask) {
        switch task.backupType {
        case .ftp:
            FTPService.shared.cancelCurrentTask()
        case .sftp:
            SFTPService.shared.cancelCurrentTask()
        case .webdav:
            WebDAVService.shared.cancelCurrentTask()
        case .s3:
            S3Service.shared.cancelCurrentTask()
        }
        
        // Update task status to cancelled
        task.backupStatus = .cancelled
        task.progress = 0.0
        task.currentFile = nil
        resetCurrentFileProgress(for: task)
        
        debugLog("🚫 BackupFlow: Görev iptal edildi: \(task.displayName)")
    }

    /// Called by BGTask expiration handlers. Raw socket transfers (FTP/SFTP) must be
    /// cancelled before iOS reclaims the execution window; WebDAV uses a background
    /// URLSession managed by the system daemon and should not be cancelled here.
    public func cancelActiveBackgroundBackup() {
        guard let taskID = activeBackgroundTaskID,
              let container = Self.sharedModelContainer else { return }

        let context = ModelContext(container)
        let descriptor = FetchDescriptor<BackupTask>()
        guard let tasks = try? context.fetch(descriptor),
              let task = tasks.first(where: { $0.id == taskID }) else { return }

        switch task.backupType {
        case .ftp:
            backgroundExpirationTaskIDs.insert(task.id)
            FTPService.shared.cancelForBackgroundExpiration()
        case .sftp:
            backgroundExpirationTaskIDs.insert(task.id)
            SFTPService.shared.cancelForBackgroundExpiration()
        case .webdav, .s3:
            debugLog("ℹ️ BGTaskScheduler: Arka plan URLSession ile devam ediyor, iptal edilmedi: \(task.displayName)")
            return
        }
        task.backupStatus = .cancelled
        task.lastError = BackupServiceError.cancelled.localizedDescription
        task.nextRunTime = Date().addingTimeInterval(15 * 60)
        try? context.save()
        notifier.refreshReminder(for: task)
        debugLog("⏱️ BGTaskScheduler: Süresi dolan aktif yedek iptal edildi: \(task.displayName)")
    }
    
    /// Entry point for backups the user starts explicitly (buttons, notification actions).
    /// FTP/SFTP runs go through a continued processing task when available so they keep
    /// running after the app is backgrounded; everything else runs directly as before.
    /// - Parameters:
    ///   - task: The backup task to run.
    ///   - ignoreWiFiRequirement: The user confirmed starting this run without Wi-Fi.
    public func startUserInitiatedBackup(task: BackupTask, ignoreWiFiRequirement: Bool = false) {
        Self.clearInterruptedWebDAVTask(task.id)
        userStartedTaskIDs[task.id] = Date()
        if ignoreWiFiRequirement {
            wifiOverrideTaskIDs[task.id] = Date()
        }
        if ContinuedBackupRunner.shared.start(task: task) { return }
        Task {
            try? await performBackup(task: task, bypassThrottle: true, bypassConditions: true)
        }
    }

    /// Whether starting this task now should first ask the user to go ahead without Wi-Fi.
    public func needsWiFiConfirmation(for task: BackupTask) -> Bool {
        task.requiresWiFi && isOnWiFi == false
    }

    // MARK: - Timer Management
    @MainActor
    private func scheduleTask(_ task: BackupTask) async {
        // Skip if paused, manual, or disabled
        if task.isPaused {
            debugLog("⏸️ BackupFlow: Görev duraklatılmış, zamanlama atlanıyor: \(task.displayName)")
            return
        }
        if case .manual = task.frequency {
            debugLog("📝 BackupFlow: Manuel görev, zamanlama atlanıyor: \(task.displayName)")
            return
        }
        if !task.isEnabled {
            debugLog("🚫 BackupFlow: Devre dışı görev, zamanlama atlanıyor: \(task.displayName)")
            return
        }

        // Cancel any existing legacy timer for this task to be safe
        cancelTimer(for: task.id)
        // A fresh schedule starts over; an earlier wait for Wi-Fi no longer applies.
        task.wifiWaitDeadline = nil

        // Calculate and set the next run time
        guard let nextRunTime = calculateNextRunTime(for: task) else {
            debugLog("❌ BackupFlow: Sonraki çalışma zamanı hesaplanamadı: \(task.displayName)")
            return
        }
        task.nextRunTime = nextRunTime
        if let context = task.modelContext {
            do {
                try context.save()
            } catch {
                debugLog("❌ BackupFlow: nextRunTime kaydedilemedi: \(error)")
            }
        }
        notifier.refreshReminder(for: task)
        
        let timeUntilNextRun = nextRunTime.timeIntervalSinceNow
        
        // Zamanlayıcıyı sadece 10 saniyeden daha uzun bir süre varsa kur
        // Bu, anlık veya çok yakın görevler için gereksiz timer oluşturmayı önler
        if timeUntilNextRun > 10 {
            let newTimer = Timer(fireAt: nextRunTime, interval: 0, target: self, selector: #selector(timerFired), userInfo: ["taskId": task.id], repeats: false)
            RunLoop.main.add(newTimer, forMode: .common)
            scheduledTimers[task.id] = newTimer
            
            debugLog("✅ BackupFlow: Görev zamanlayıcı ile planlandı: \(task.displayName) -> \(userLocalDateFormatter.string(from: nextRunTime))")
        } else {
            // Eğer görev çok yakında ise, doğrudan tetikle
            debugLog("ℹ️ BackupFlow: Görev çok yakında, doğrudan tetikleniyor: \(task.displayName)")
            Task {
                try? await performBackup(task: task)
            }
        }
        
        // Also schedule with BGTaskScheduler as a fallback
        scheduleAppRefresh()
        scheduleProcessingTask()
    }
    
    @MainActor
    private func cancelTimer(for taskId: UUID) {
        if let timer = scheduledTimers[taskId] {
            timer.invalidate()
            scheduledTimers.removeValue(forKey: taskId)
            debugLog("🚫 BackupFlow: Timer iptal edildi: \(taskId)")
        }
    }
    
    /// Re-arms the in-app timer at the task's current `nextRunTime` after it was moved
    /// (skipped or postponed), so the stale timer doesn't still run the old occurrence.
    @MainActor
    func rearmTimer(for task: BackupTask) {
        cancelTimer(for: task.id)
        guard task.isEnabled, !task.isPaused, task.frequency != .manual,
              let nextRunTime = task.nextRunTime, nextRunTime.timeIntervalSinceNow > 10 else { return }
        let newTimer = Timer(fireAt: nextRunTime, interval: 0, target: self, selector: #selector(timerFired), userInfo: ["taskId": task.id], repeats: false)
        RunLoop.main.add(newTimer, forMode: .common)
        scheduledTimers[task.id] = newTimer
    }

    @objc private func timerFired(timer: Timer) {
        guard let userInfo = timer.userInfo as? [String: Any],
              let taskId = userInfo["taskId"] as? UUID else {
            debugLog("❌ BackupFlow: Timer tetiklendi ancak görev ID'si bulunamadı")
            return
        }
        
        debugLog("⏰ BackupFlow: Timer tetiklendi: \(taskId)")
        scheduledTimers.removeValue(forKey: taskId)

        let isActive = UIApplication.shared.applicationState == .active

        // Find the task and perform the backup
        Task {
            guard let container = Self.sharedModelContainer else {
                debugLog("❌ BackupFlow: ModelContainer bulunamadı (timerFired)")
                return
            }
            let context = ModelContext(container)
            var descriptor = FetchDescriptor<BackupTask>(
                predicate: #Predicate { $0.id == taskId }
            )
            descriptor.fetchLimit = 1

            if let taskToRun = try? context.fetch(descriptor).first {
                // A timer that came due while the app was suspended fires the moment anything
                // wakes the app, including a notification response, before that response is
                // handled. Starting here would run an FTP/SFTP backup the user just skipped
                // with the reminder's "Cancel"; for those, checkMissedTimers runs the task
                // once the app comes forward, and the reminder covers the background.
                // WebDAV has no reminder, so its timer still runs in the background.
                if !isActive, taskToRun.backupType != .webdav && taskToRun.backupType != .s3 {
                    debugLog("ℹ️ BackupFlow: Uygulama aktif değil; zamanlayıcı yedeği başlatmadı: \(taskToRun.displayName)")
                    return
                }
                // The run was skipped or postponed after this timer was armed.
                if let nextRunTime = taskToRun.nextRunTime, nextRunTime.timeIntervalSinceNow > 10 {
                    debugLog("ℹ️ BackupFlow: Görevin zamanı ileri alınmış; zamanlayıcı yedeği başlatmadı: \(taskToRun.displayName)")
                    return
                }
                debugLog("▶️ BackupFlow: Timer'dan yedekleme başlatılıyor: \(taskToRun.displayName)")
                try? await performBackup(task: taskToRun)
            } else {
                debugLog("❌ BackupFlow: Timer tetiklendi ancak görev veritabanında bulunamadı: \(taskId)")
            }
        }
    }

    // MARK: - Helper Methods
    func calculateNextRunTime(for task: BackupTask) -> Date? {
        let now = Date()
        let calendar = Calendar.current
        
        switch task.frequency {
        case .manual:
            return nil
            
        case .daily(let time):
            var components = calendar.dateComponents([.year, .month, .day], from: now)
            components.hour = time.hour
            components.minute = time.minute
            components.second = 0
            
            guard let scheduledToday = calendar.date(from: components) else { return nil }
            
            if scheduledToday > now {
                return scheduledToday
            } else {
                return calendar.date(byAdding: .day, value: 1, to: scheduledToday)
            }
            
        case .weekly(let day, let time):
            let targetWeekday = day // 1 = Sunday
            var components = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: now)
            components.weekday = targetWeekday
            components.hour = time.hour
            components.minute = time.minute
            components.second = 0
            
            guard let scheduledThisWeek = calendar.date(from: components) else { return nil }
            
            if scheduledThisWeek > now {
                return scheduledThisWeek
            } else {
                return calendar.date(byAdding: .weekOfYear, value: 1, to: scheduledThisWeek)
            }
        case .monthly(let day, let time):
            let safeDay = max(1, min(31, day))
            var components = calendar.dateComponents([.year, .month], from: now)
            components.day = safeDay
            components.hour = time.hour
            components.minute = time.minute
            components.second = 0

            func validMonthlyDate(from components: DateComponents) -> Date? {
                guard let date = calendar.date(from: components),
                      calendar.component(.day, from: date) == safeDay else {
                    return nil
                }
                return date
            }

            if let scheduledThisMonth = validMonthlyDate(from: components), scheduledThisMonth > now {
                return scheduledThisMonth
            }

            for offset in 1...12 {
                guard let nextMonth = calendar.date(byAdding: .month, value: offset, to: now) else { continue }
                var nextComponents = calendar.dateComponents([.year, .month], from: nextMonth)
                nextComponents.day = safeDay
                nextComponents.hour = time.hour
                nextComponents.minute = time.minute
                nextComponents.second = 0
                if let date = validMonthlyDate(from: nextComponents), date > now {
                    return date
                }
            }
            return nil
        case .intervalHours(let hours):
            let interval = TimeInterval(max(1, hours) * 3600)
            if let nextRun = task.nextRunTime, nextRun > now {
                return nextRun
            }
            return Date().addingTimeInterval(interval)
        }
    }

    // MARK: - Background Task Management (Compatibility)
    public func cancelAllBackgroundTasks() {
        // Cancel all active timers (replacement for background tasks)
        for timer in scheduledTimers.values {
            timer.invalidate()
        }
        scheduledTimers.removeAll()
        debugLog("🚫 BackupFlow: Tüm timer'lar iptal edildi")
    }

    // MARK: - BGTaskScheduler Integration
    /// iOS arka plan yenileme görevi planlar.
    public func scheduleAppRefresh() {
        let identifier = (Bundle.main.bundleIdentifier ?? "tamersavasci.BackupFlow") + ".backupTask"

        // En erken tarih hesapla
        let earliestDate: Date? = {
            guard let container = Self.sharedModelContainer else { return nil }
            let context = ModelContext(container)
            if let tasks = try? context.fetch(FetchDescriptor<BackupTask>()) {
                return tasks
                    .filter { $0.isEnabled && !$0.isPaused && $0.frequency != .manual }
                    .compactMap { $0.nextRunTime }
                    .sorted().first
            }
            return nil
        }()

        let request = BGAppRefreshTaskRequest(identifier: identifier)
        if let earliestDate = earliestDate {
            let now = Date()
            request.earliestBeginDate = earliestDate < now ? now.addingTimeInterval(60) : earliestDate
        } else {
            // Hiç görev yoksa 1 saat sonrası
            request.earliestBeginDate = Date().addingTimeInterval(3600)
        }
        
        let id = identifier
        if let last = lastSubmitByIdentifier[id], Date().timeIntervalSince(last) < 60 {
            return
        }

        do {
            try BGTaskScheduler.shared.submit(request)
            lastBGSubmitAt = Date()
            lastSubmitByIdentifier[id] = Date()
            if let d = request.earliestBeginDate {
                debugLog("✅ BGTaskScheduler: App refresh görevi planlandı -> \(userLocalDateFormatter.string(from: d))")
            } else {
                debugLog("✅ BGTaskScheduler: App refresh görevi planlandı (tarih yok)")
            }
        } catch {
            let nsError = error as NSError
            var reason = "bilinmeyen"
            if nsError.domain == "BGTaskSchedulerErrorDomain" {
                switch nsError.code {
                case 1: reason = "notPermitted (Background Modes veya identifier)"
                case 2: reason = "tooManyPendingTaskRequests"
                case 3: reason = "noSuchTaskRequest (identifier yanlış?)"
                default: break
                }
            }
            debugLog("❌ BGTaskScheduler: Görev planlanamadı (code=\(nsError.code) reason=\(reason)): \(error)")
            debugLog("⛑ Fallback: Foreground timer'lar çalışmaya devam edecek.")
        }
    }
    
    /// Missed timer kontrolü - BGTask tarafından çağrılır
    public func checkMissedTimers() async {
        // One activation can report "active" twice; a concurrent pass would find the
        // same due tasks again.
        guard !isCheckingMissedTimers else { return }
        isCheckingMissedTimers = true
        defer { isCheckingMissedTimers = false }

        guard let container = Self.sharedModelContainer else {
            debugLog("❌ checkMissedTimers: ModelContainer yok")
            return
        }
        
        let context = ModelContext(container)
        let now = Date()
        let descriptor = FetchDescriptor<BackupTask>()
        
        guard let tasks = try? context.fetch(descriptor) else {
            debugLog("❌ checkMissedTimers: Görevler yüklenemedi")
            return
        }
        
        debugLog("🔍 checkMissedTimers: \(tasks.count) görev kontrol ediliyor")
        
        let interruptedWebDAVIDs = Self.pendingInterruptedWebDAVTaskIDs()
        if !interruptedWebDAVIDs.isEmpty,
           UIApplication.shared.applicationState == .active,
           !isProcessing {
            for task in tasks where interruptedWebDAVIDs.contains(task.id) {
                guard (task.backupType == .webdav || task.backupType == .s3), task.isEnabled, !task.isPaused else {
                    Self.clearInterruptedWebDAVTask(task.id)
                    continue
                }
                guard !runningTaskIDs.contains(task.id) else { continue }
                guard Self.consumeInterruptedWebDAVTaskID(task.id) else { continue }
                debugLog("🔄 checkMissedTimers: Yarıda kalan WebDAV görevi otomatik devam ettiriliyor: \(task.displayName)")
                try? await performBackup(task: task, bypassThrottle: true)
            }
        }

        for task in tasks {
            guard !task.isPaused, task.isEnabled else { continue }
            if case .manual = task.frequency { continue }
            // Already running, or the user just started it and its run is about to begin.
            if runningTaskIDs.contains(task.id) { continue }
            if let startedAt = userStartedTaskIDs[task.id], now.timeIntervalSince(startedAt) < 60 { continue }

            if let nextRunTime = task.nextRunTime {
                let timeDiff = now.timeIntervalSince(nextRunTime)
                
                // Timer 2+ dakika geç kalmışsa manuel tetikle. A due task with no pending
                // timer (it fired while the app was inactive and skipped the run) must not
                // wait out that grace period, or opening the app shortly after would miss it.
                let hasPendingTimer = scheduledTimers[task.id] != nil
                // A run waiting for Wi-Fi goes as soon as Wi-Fi is back, not at its next retry.
                let wifiReturned = task.wifiWaitDeadline != nil && isOnWiFi == true
                if timeDiff > 120 || (timeDiff >= 0 && !hasPendingTimer) || wifiReturned {
                    debugLog("⚠️ checkMissedTimers: Kaçırılmış görev tespit edildi: \(task.displayName)")
                    debugLog("   📅 Planlanmış: \(userLocalDateFormatter.string(from: nextRunTime))")
                    debugLog("   📅 Şu anda: \(userLocalDateFormatter.string(from: now))")
                    debugLog("   ⏰ Gecikme: \(String(format: "%.1f", timeDiff)) saniye")
                    
                    // App state kontrol et
                    let isActive: Bool = {
                        return UIApplication.shared.applicationState == .active
                    }()
                    if isActive {
                        if let last = lastRunAtByTask[task.id], Date().timeIntervalSince(last) < minRunInterval {
                            debugLog("ℹ️ checkMissedTimers: Minimum aralık dolmadı, atlanıyor")
                            continue
                        }
                        if isProcessing {
                            debugLog("ℹ️ checkMissedTimers: Aktif işlem var, tetikleme atlandı")
                            continue
                        }
                        debugLog("📱 checkMissedTimers: App aktif - Yedekleme başlatılıyor")
                        // The pending Wi-Fi retry timer would start this run a second time.
                        if wifiReturned { cancelTimer(for: task.id) }
                        try? await performBackup(task: task)
                    } else {
                        if isProcessing {
                            debugLog("ℹ️ checkMissedTimers: App arka planda ama aktif işlem var, tetikleme atlandı")
                            continue
                        }
                        debugLog("🌙 checkMissedTimers: App arka planda - otomatik yedekleme deneniyor")
                        if wifiReturned { cancelTimer(for: task.id) }
                        do {
                            try await performBackup(task: task, bypassThrottle: true)
                        } catch {
                            debugLog("⚠️ checkMissedTimers: Arka plan otomatik yedekleme başarısız, bildirim fallback: \(error)")
                            notifier.sendScheduledBackupNotification(for: task)
                        }
                    }
                }
            }
        }
    }

    /// Arka plan görevi tetiklendiğinde çağrılır.
    public func executeBackgroundTask() async -> Bool {
        // Re-entrancy guard: allow only one background execution at a time
        if isProcessing {
            // Another backup is already running (foreground/background). Treat as handled.
            debugLog("ℹ️ BGTaskScheduler: Zaten bir işlem sürüyor, yeni görev başarılı kabul edilerek atlandı")
            return true
        }
        
        // İşlem başladığını işaretle
        await MainActor.run {
            isProcessing = true
        }
        
        defer {
            // İşlem bittiğinde işareti temizle
            Task { @MainActor in
                isProcessing = false
            }
        }

        guard let container = Self.sharedModelContainer else {
            debugLog("❌ BGTaskScheduler: ModelContainer yok")
            return false
        }
        let context = ModelContext(container)
        let now = Date()
        let descriptor = FetchDescriptor<BackupTask>()
        guard let tasks = try? context.fetch(descriptor), !tasks.isEmpty else {
            debugLog("ℹ️ BGTaskScheduler: Çalışacak görev yok")
            return true
        }
        // iOS arka plan uyandırmalarında saat birkaç dakika erken veya geç tetiklenebilir;
        // 5 dakikalık tolerans penceresi (next <= now + 300) tanımlanır.
        // Ayrıca önceki oturumda arka planda kesilen WebDAV görevleri (manuel dahil) otomatik devam ettirilir.
        let executionWindow = now.addingTimeInterval(300)
        let interruptedWebDAVIDs = Self.pendingInterruptedWebDAVTaskIDs()
        let dueTasks = tasks.filter { task in
            guard !task.isPaused, task.isEnabled else { return false }
            if (task.backupType == .webdav || task.backupType == .s3) && interruptedWebDAVIDs.contains(task.id) {
                return true
            }
            // Exclude manual tasks unless resuming an interrupted WebDAV job
            if case .manual = task.frequency { return false }
            if let next = task.nextRunTime { return next <= executionWindow }
            return false
        }
        if dueTasks.isEmpty {
            debugLog("⏱️ BGTaskScheduler: Zamanı gelen görev yok, yeniden planlanıyor")
            scheduleAppRefresh()
            scheduleProcessingTask()
            return true
        }
        
        await notifier.sendBackgroundTaskStartedNotification(taskCount: dueTasks.count)

        debugLog("🚀 BGTaskScheduler: \(dueTasks.count) görev arka planda yürütülecek")
        
        var anySuccess = false
        for taskToRun in dueTasks {
            activeBackgroundTaskID = taskToRun.id
            if (taskToRun.backupType == .webdav || taskToRun.backupType == .s3) && interruptedWebDAVIDs.contains(taskToRun.id) {
                Self.consumeInterruptedWebDAVTaskID(taskToRun.id)
                debugLog("🔄 BGTaskScheduler: Yarıda kalan arka plan URLSession görevi devam ettiriliyor: \(taskToRun.displayName)")
            }

            
            debugLog("📱 BGTaskScheduler: Arka plan görevi başlatılıyor: \(taskToRun.displayName)")
            do {
                try await performBackup(task: taskToRun, bypassThrottle: true)
                anySuccess = true
                debugLog("✅ BGTaskScheduler: Arka plan görevi başarıyla tamamlandı: \(taskToRun.displayName)")
            } catch {
                debugLog("⚠️ BGTaskScheduler: Arka plan görevi başarısız -> \(taskToRun.displayName) - \(error)")
            }
            if activeBackgroundTaskID == taskToRun.id {
                activeBackgroundTaskID = nil
            }
        }
        
        scheduleAppRefresh()
        scheduleProcessingTask()
        return anySuccess
    }
}

// MARK: - In-Memory Task Lock (Prevents Concurrent Backup & Restore on Same Task)

nonisolated final class SmartRestoreTaskLock: @unchecked Sendable {
    static let shared = SmartRestoreTaskLock()

    private let lock = NSLock()
    private var activeRestoreTaskIDs: Set<UUID> = []

    private init() {}

    func isRestoreActive(for taskID: UUID) -> Bool {
        lock.withLock {
            activeRestoreTaskIDs.contains(taskID)
        }
    }

    @discardableResult
    func acquireRestoreLock(for taskID: UUID) -> Bool {
        lock.withLock {
            guard !activeRestoreTaskIDs.contains(taskID) else { return false }
            activeRestoreTaskIDs.insert(taskID)
            return true
        }
    }

    func releaseRestoreLock(for taskID: UUID) {
        lock.withLock {
            _ = activeRestoreTaskIDs.remove(taskID)
        }
    }
}
