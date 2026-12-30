import Foundation

/// Lightweight 13-language localization helper for `BackupFlowShareExtension`.
enum ShareL10n {
    private static var activeLanguage: String {
        if let groupDefaults = UserDefaults(suiteName: ShareInboxStore.appGroupID),
           let stored = groupDefaults.string(forKey: "selectedLanguageCode"),
           !stored.isEmpty {
            return normalize(stored)
        }
        return normalize(Locale.preferredLanguages.first ?? "en")
    }

    private static func normalize(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.hasPrefix("zh-hant") || lower.hasPrefix("zh-tw") || lower.hasPrefix("zh-hk") {
            return "zh-Hant"
        }
        let prefix = String(lower.split(separator: "-").first ?? "en")
        let supported: Set<String> = ["en", "tr", "de", "fr", "es", "pt", "ru", "ar", "zh", "ja", "ko", "hi"]
        return supported.contains(prefix) ? prefix : "en"
    }

    static func tr(_ key: String) -> String {
        let lang = activeLanguage
        return table[lang]?[key] ?? table["en"]?[key] ?? key
    }

    static func itemsCount(_ count: Int) -> String {
        String(format: tr("items_count"), count)
    }

    private static let table: [String: [String: String]] = [
        "en": [
            "title": "Send to BackupFlow",
            "cancel": "Cancel",
            "items_section": "Shared Items",
            "items_count": "%d items ready",
            "destination_section": "Destination Server",
            "subfolder_label": "Subfolder (optional)",
            "subfolder_placeholder": "e.g. Shared",
            "send_now": "Send Now",
            "queue_only": "Add to Queue",
            "preparing": "Preparing files…",
            "queued_done": "Added to Queue",
            "no_targets_title": "No Server Configured",
            "no_targets_body": "Open BackupFlow first and save an SFTP, WebDAV, or FTP destination task.",
            "open_app": "Open BackupFlow",
            "no_items_error": "Could not read the shared items."
        ],
        "tr": [
            "title": "BackupFlow’a Gönder",
            "cancel": "İptal",
            "items_section": "Paylaşılan Öğeler",
            "items_count": "%d öğe hazır",
            "destination_section": "Hedef Sunucu",
            "subfolder_label": "Alt Klasör (isteğe bağlı)",
            "subfolder_placeholder": "ör. Paylasilanlar",
            "send_now": "Şimdi Gönder",
            "queue_only": "Kuyruğa Ekle",
            "preparing": "Dosyalar hazırlanıyor…",
            "queued_done": "Kuyruğa Eklendi",
            "no_targets_title": "Kayıtlı Sunucu Yok",
            "no_targets_body": "Önce BackupFlow uygulamasını açıp bir SFTP, WebDAV veya FTP hedef görevi kaydedin.",
            "open_app": "BackupFlow’u Aç",
            "no_items_error": "Paylaşılan öğeler okunamadı."
        ],
        "de": [
            "title": "An BackupFlow senden",
            "cancel": "Abbrechen",
            "items_section": "Geteilte Elemente",
            "items_count": "%d Elemente bereit",
            "destination_section": "Zielserver",
            "subfolder_label": "Unterordner (optional)",
            "subfolder_placeholder": "z. B. Geteilt",
            "send_now": "Jetzt senden",
            "queue_only": "Zur Warteschlange",
            "preparing": "Dateien werden vorbereitet…",
            "queued_done": "Zur Warteschlange hinzugefügt",
            "no_targets_title": "Kein Server konfiguriert",
            "no_targets_body": "Öffnen Sie zuerst BackupFlow und speichern Sie ein SFTP-, WebDAV- oder FTP-Ziel.",
            "open_app": "BackupFlow öffnen",
            "no_items_error": "Geteilte Elemente konnten nicht gelesen werden."
        ],
        "fr": [
            "title": "Envoyer vers BackupFlow",
            "cancel": "Annuler",
            "items_section": "Éléments partagés",
            "items_count": "%d éléments prêts",
            "destination_section": "Serveur de destination",
            "subfolder_label": "Sous-dossier (optionnel)",
            "subfolder_placeholder": "ex. Partages",
            "send_now": "Envoyer maintenant",
            "queue_only": "Ajouter à la file",
            "preparing": "Préparation des fichiers…",
            "queued_done": "Ajouté à la file",
            "no_targets_title": "Aucun serveur configuré",
            "no_targets_body": "Ouvrez d’abord BackupFlow et enregistrez une tâche SFTP, WebDAV ou FTP.",
            "open_app": "Ouvrir BackupFlow",
            "no_items_error": "Impossible de lire les éléments partagés."
        ],
        "es": [
            "title": "Enviar a BackupFlow",
            "cancel": "Cancelar",
            "items_section": "Elementos compartidos",
            "items_count": "%d elementos listos",
            "destination_section": "Servidor de destino",
            "subfolder_label": "Subcarpeta (opcional)",
            "subfolder_placeholder": "p. ej. Compartidos",
            "send_now": "Enviar ahora",
            "queue_only": "Añadir a la cola",
            "preparing": "Preparando archivos…",
            "queued_done": "Añadido a la cola",
            "no_targets_title": "Sin servidor configurado",
            "no_targets_body": "Abre primero BackupFlow y guarda una tarea SFTP, WebDAV o FTP.",
            "open_app": "Abrir BackupFlow",
            "no_items_error": "No se pudieron leer los elementos compartidos."
        ],
        "pt": [
            "title": "Enviar para o BackupFlow",
            "cancel": "Cancelar",
            "items_section": "Itens compartilhados",
            "items_count": "%d itens prontos",
            "destination_section": "Servidor de destino",
            "subfolder_label": "Subpasta (opcional)",
            "subfolder_placeholder": "ex. Compartilhados",
            "send_now": "Enviar agora",
            "queue_only": "Adicionar à fila",
            "preparing": "Preparando arquivos…",
            "queued_done": "Adicionado à fila",
            "no_targets_title": "Nenhum servidor configurado",
            "no_targets_body": "Abra primeiro o BackupFlow e salve uma tarefa SFTP, WebDAV ou FTP.",
            "open_app": "Abrir BackupFlow",
            "no_items_error": "Não foi possível ler os itens compartilhados."
        ],
        "ru": [
            "title": "Отправить в BackupFlow",
            "cancel": "Отмена",
            "items_section": "Выбранные файлы",
            "items_count": "Готово объектов: %d",
            "destination_section": "Целевой сервер",
            "subfolder_label": "Подпапка (необязательно)",
            "subfolder_placeholder": "напр. Shared",
            "send_now": "Отправить сейчас",
            "queue_only": "В очередь",
            "preparing": "Подготовка файлов…",
            "queued_done": "Добавлено в очередь",
            "no_targets_title": "Нет настроенных серверов",
            "no_targets_body": "Сначала откройте BackupFlow и добавьте задачу SFTP, WebDAV или FTP.",
            "open_app": "Открыть BackupFlow",
            "no_items_error": "Не удалось прочитать выбранные файлы."
        ],
        "ar": [
            "title": "إرسال إلى BackupFlow",
            "cancel": "إلغاء",
            "items_section": "العناصر المشاركة",
            "items_count": "%d عناصر جاهزة",
            "destination_section": "الخادم الهدف",
            "subfolder_label": "مجلد فرعي (اختياري)",
            "subfolder_placeholder": "مثال: Shared",
            "send_now": "إرسال الآن",
            "queue_only": "إضافة إلى قائمة الانتظار",
            "preparing": "جارٍ تحضير الملفات…",
            "queued_done": "تمت الإضافة للقائمة",
            "no_targets_title": "لا يوجد خادم مُعدّ",
            "no_targets_body": "افتح BackupFlow أولاً واحفظ مهمة SFTP أو WebDAV أو FTP.",
            "open_app": "فتح BackupFlow",
            "no_items_error": "تعذرت قراءة العناصر المشاركة."
        ],
        "zh": [
            "title": "发送到 BackupFlow",
            "cancel": "取消",
            "items_section": "共享项目",
            "items_count": "%d 个项目已就绪",
            "destination_section": "目标服务器",
            "subfolder_label": "子文件夹（可选）",
            "subfolder_placeholder": "例如 Shared",
            "send_now": "立即发送",
            "queue_only": "加入队列",
            "preparing": "正在准备文件…",
            "queued_done": "已加入队列",
            "no_targets_title": "未配置服务器",
            "no_targets_body": "请先打开 BackupFlow 并保存一个 SFTP、WebDAV 或 FTP 目标任务。",
            "open_app": "打开 BackupFlow",
            "no_items_error": "无法读取共享项目。"
        ],
        "zh-Hant": [
            "title": "傳送到 BackupFlow",
            "cancel": "取消",
            "items_section": "分享項目",
            "items_count": "%d 個項目已就緒",
            "destination_section": "目標伺服器",
            "subfolder_label": "子資料夾（選填）",
            "subfolder_placeholder": "例如 Shared",
            "send_now": "立即傳送",
            "queue_only": "加入佇列",
            "preparing": "正在準備檔案…",
            "queued_done": "已加入佇列",
            "no_targets_title": "尚未設定伺服器",
            "no_targets_body": "請先開啟 BackupFlow 並儲存 SFTP、WebDAV 或 FTP 目標任務。",
            "open_app": "開啟 BackupFlow",
            "no_items_error": "無法讀取分享項目。"
        ],
        "ja": [
            "title": "BackupFlow に送信",
            "cancel": "キャンセル",
            "items_section": "共有アイテム",
            "items_count": "%d 件の準備完了",
            "destination_section": "送信先サーバー",
            "subfolder_label": "サブフォルダ（任意）",
            "subfolder_placeholder": "例: Shared",
            "send_now": "今すぐ送信",
            "queue_only": "キューに追加",
            "preparing": "ファイルを準備中…",
            "queued_done": "キューに追加しました",
            "no_targets_title": "サーバーが未設定です",
            "no_targets_body": "先に BackupFlow を開いて SFTP、WebDAV、または FTP タスクを保存してください。",
            "open_app": "BackupFlow を開く",
            "no_items_error": "共有アイテムを読み込めませんでした。"
        ],
        "ko": [
            "title": "BackupFlow로 보내기",
            "cancel": "취소",
            "items_section": "공유 항목",
            "items_count": "%d개 항목 준비됨",
            "destination_section": "대상 서버",
            "subfolder_label": "하위 폴더 (선택 사항)",
            "subfolder_placeholder": "예: Shared",
            "send_now": "지금 보내기",
            "queue_only": "대기열에 추가",
            "preparing": "파일 준비 중…",
            "queued_done": "대기열에 추가됨",
            "no_targets_title": "설정된 서버 없음",
            "no_targets_body": "먼저 BackupFlow를 열어 SFTP, WebDAV 또는 FTP 대상 작업을 저장하세요.",
            "open_app": "BackupFlow 열기",
            "no_items_error": "공유된 항목을 읽을 수 없습니다."
        ],
        "hi": [
            "title": "BackupFlow पर भेजें",
            "cancel": "रद्द करें",
            "items_section": "साझा आइटम",
            "items_count": "%d आइटम तैयार",
            "destination_section": "गंतव्य सर्वर",
            "subfolder_label": "उप-फ़ोल्डर (वैकल्पिक)",
            "subfolder_placeholder": "जैसे Shared",
            "send_now": "अभी भेजें",
            "queue_only": "कतार में जोड़ें",
            "preparing": "फ़ाइलें तैयार हो रही हैं…",
            "queued_done": "कतार में जोड़ा गया",
            "no_targets_title": "कोई सर्वर कॉन्फ़िगर नहीं है",
            "no_targets_body": "पहले BackupFlow खोलें और SFTP, WebDAV या FTP कार्य सहेजें।",
            "open_app": "BackupFlow खोलें",
            "no_items_error": "साझा किए गए आइटम पढ़े नहीं जा सके।"
        ]
    ]
}
