# Yerel Ağ Sunucu Keşif Mimarisi ve Uçtan Uca WebDAV TOFU Bağlantısı — Tasarım Dokümanı

**Tarih:** 2026-12-14  
**Durum:** Onaylandı  
**Kapsam:** `BackupFlow` iOS yerel ağda FTP, SFTP ve WebDAV sunucu keşfi + self-signed WebDAV TOFU bağlantı entegrasyonu

---

## 1. Amaç ve Neden (Intent & Why)

`BackupFlow` kullanıcıları ev veya ofis ağlarındaki NAS cihazlarına (Synology, QNAP, TrueNAS), bilgisayarlara (Linux, Windows, macOS, Raspberry Pi), router depolamalarına ve kendi barındırdıkları servislere (Nextcloud, Docker WebDAV/SFTP/FTP konteynerleri) yedekleme yapar.

Mevcut yapıda iki engel bulunmaktadır:
1. `LocalServerDiscoveryService` yalnızca dört Bonjour (`mDNS`) servisini dinlediği, `_ssh._tcp` yayınlarını kapsamadığı, Bonjour yayını yapmayan cihazlar için `/24` alt ağ taraması içermediği ve Yerel Ağ izni reddedildiğinde (`NWBrowser.State.waiting`) kullanıcıyı uyarmadığı için ev ağındaki sunucuların büyük bölümünü bulamamaktadır.
2. Yerel IP'deki HTTPS WebDAV sunucularının (ör. Synology `:5006`, yerel Nextcloud `:443`) neredeyse tamamı self-signed sertifika kullanmaktadır. Kod tabanında `WebDAVCertificateStore` (TOFU SHA-256) bulunmasına rağmen `FilesProvider/RemoteSession` ve `WebDAVService` bağlantı/test akışına bağlanmadığı için keşfedilen self-signed sunuculara bağlantı kurulamamaktadır.

Bu tasarımın amacı; kullanıcı **"Ağı Tara"** düğmesine bastığında hem Bonjour ilanlarını anında listeleyen hem de arka planda `/24` yerel alt ağı hızlıca tarayıp gerçek **FTP, SFTP ve WebDAV** hedeflerini modem/yazıcı gibi alakasız web panellerinden ayıklayarak tek dokunuşla forma dolduran ve self-signed WebDAV sunucularına da TOFU SHA-256 güvencesiyle uçtan uca bağlanabilen bir mimari kurmaktır.

---

## 2. Hedefler, Kapsam Dışı Olanlar ve Anti-Hedefler

### Hedefler (Goals)
1. `BackupFlow`'un desteklediği üç yedekleme protokolünü (**FTP, SFTP, WebDAV**) hem Bonjour hem aktif `/24` LAN taramasıyla bulmak.
2. Bonjour sonuçlarını anında göstermek; aktif tarama ilerlerken bulunan sunucuları ilerleme göstergesi eşliğinde canlı (streaming) olarak listeye akıtmak.
3. Ev ağındaki modem, yazıcı ve akıllı TV gibi sıradan HTTP panellerini WebDAV doğrulamasıyla (`OPTIONS` / `PROPFIND Depth: 0`) eleyerek sahte WebDAV kalabalığını önlemek.
4. Aynı IP adresinde birden fazla protokol sunan cihazları **tek satırda, çoklu protokol rozetiyle (tıklanabilir chip)** birleştirmek.
5. Seçilen protokol rozetine veya satıra dokunulduğunda yedekleme formunu (`protokol`, `host`, `port` ve WebDAV için tespit edilen `endpoint yolu`) eksiksiz doldurup kullanıcıya yalnızca kullanıcı adı/parola girişini bırakmak.
6. Yerel Ağ izni reddi, Wi-Fi'ye bağlı olmama (hücresel/çevrimdışı) ve aktif VPN durumlarını net uyarı bantlarıyla göstermek.
7. Keşfedilen (veya elle girilen) self-signed HTTPS WebDAV sunucularına bağlanırken mevcut `WebDAVCertificateStore` üzerinden uçtan uca **TOFU SHA-256** sertifika sabitlemesini (`testConnection`, `RemoteFolderPicker`, ön plan ve arka plan yedekleme) çalıştırmak.

### Kapsam Dışı Olanlar (Non-Goals)
- SMB, AFP, NFS veya S3 gibi `BackupFlow`'un yedekleme yapmadığı protokolleri keşfetmek.
- `/24`'ten daha geniş kurumsal alt ağları (`/16`, `/8`) tam taramak veya karmaşık port tarayıcı ayar ekranı sunmak.
- Keşif aşamasında kullanıcı adı/parola denemesi yapmak veya uzak dizin listelemek.

### Anti-Hedefler (Anti-Goals — Teknik Olarak Çalışsa Bile Başarısızlık Sayılacak Durumlar)
- Ağdaki her açık `80`/`443` portunu (modem, yazıcı, IoT cihazı) doğrulanmış WebDAV sunucusu gibi ana listeye doldurmak.
- Port `22` üzerinde yalnızca SSH banner'ı görülen bir sunucuyu kesin SFTP garantisi varmış gibi etiketlemek (`"SSH/SFTP olası"` ayrımını gizlemek).
- Pasif keşif taraması sırasında kullanıcının seçmediği cihazların sertifikalarını Keychain TOFU deposuna (`WebDAVCertificateStore`) otomatik kaydetmek veya gerçek bağlantıda her sertifikaya körü körüne güvenen (`trust all`) güvensiz kod yazmak.
- Yerel Ağ izni kapalıyken veya Wi-Fi yokken sonsuza kadar dönen bir `ProgressView` göstermek.
- Manuel IP/URL girme ve "Bağlantıyı Test Et" akışını zorunlu tarama arkasına kilitlemek.

---

## 3. Kısıtlar ve Bağlayıcı Kurallar (Constraints)

1. **iOS Platform & Sandbox Kısıtları:**
   - iOS'ta ham ICMP (`ping`) veya ARP tablosu okuma izni yoktur; aktif keşif `getifaddrs` + eşzamanlı TCP bağlantıları üzerinden yapılmalıdır.
   - `Info.plist` içindeki `NSBonjourServices` dizisinde yer almayan hiçbir Bonjour servis tipi iOS tarafından uygulamaya teslim edilmez (sessizce boş döner).
   - Süreç başına açık dosya tanıtıcısı (file descriptor) limiti (~256) aşılmamalıdır (`EMFILE` koruması için aktif soket eşzamanlılığı 64–128 aralığında sınırlandırılmalıdır).
2. **App Transport Security (ATS):**
   - Yerel IP adreslerine (`192.168.x.x`, `10.x.x.x`, `172.16-31.x.x`, `.local`) düz `http://` WebDAV probu ve bağlantısı yapılabilmesi için `Info.plist` içinde `NSAppTransportSecurity -> NSAllowsLocalNetworking = true` korunmalıdır.
3. **`AGENTS.md` Kırmızı Çizgileri:**
   - **Swift 6 Katı Eşzamanlılık:** `@MainActor`, `Sendable`, `Actor` izolasyonu eksiksiz sağlanmalıdır.
   - **TOFU ve Parola Güvenliği:** Keşif probları %100 kimlik bilgisiz (`ephemeral` `URLSession`, çerezsiz, önbelleksiz) çalışır ve Keychain'e yazmaz. Gerçek bağlantıda (`WebDAVService` / `FilesProvider`) ise self-signed sertifikalar **yalnızca `WebDAVCertificateStore` TOFU SHA-256 parmak izi sabitlemesi** ile kabul edilir; sertifika değiştiğinde bağlantı reddedilir (`WebDAVCertificateError.changedCertificate`).
   - **Tasarım Sistemi & Erişilebilirlik:** `DesignSystem` renk/tipografi sabitleri, sayaçlarda `.monospacedDigit()` ve animasyonlarda `@Environment(\.accessibilityReduceMotion)` kullanılmalıdır.
   - **12 Dilde Yerelleştirme:** Tüm yeni UI metinleri 12 dildeki `Localizable.strings` dosyalarına eklenmeli ve `./validate_localizations.sh` hatasız geçmelidir.
   - **İş Modeli:** Hiçbir özellik kısıtlaması, kota veya IAP eklenemez.

---

## 4. Değerlendirilen Mimari Yaklaşımlar (Approaches)

`/24` alt ağda `254 IP × 7 port (21, 22, 80, 443, 8080, 5005, 5006) = 1.778` hedef uç nokta ve açık HTTP/HTTPS portları başına 5 aday WebDAV yolu bulunmaktadır.

### Yaklaşım A: İki Aşamalı Boru Hattı — Hızlı TCP Port Süpürmesi → Protokol Doğrulayıcı *(Seçilen Yaklaşım)*
- **Yapı:** Bonjour (`NWBrowser`) paralel çalışırken; aktif tarama önce hafif ve kısa zaman aşımlı (~400 ms) eşzamanlı TCP bağlantılarıyla açık `(IP, port)` çiftlerini tespit eder (Aşama 1), ardından yalnızca açık bulunan az sayıdaki porta ~1.5 sn bütçeli protokol doğrulayıcıları (FTP banner, SSH banner, WebDAV `OPTIONS`/`PROPFIND`) çalıştırır (Aşama 2). Sonuçlar bir `Actor` üzerinde IP bazında canlı tekilleştirilir.
- **Ödünleşim:** Ara bir kuyruk katmanı gerektirir; buna karşılık port süpürmesini çok hızlı tutarken yavaş NAS'ların TLS/HTTP yanıtlarına yeterli süre tanır, iOS dosya tanıtıcısı sınırını zorlamaz ve katmanların bağımsız birim testine olanak verir.

### Yaklaşım B: Tek Aşamalı Doğrudan Protokol & URLSession Taraması *(Elendi)*
- **Yapı:** Ayrı TCP süpürmesi olmadan tüm IP'lere doğrudan banner okuyucu ve `URLSession` HTTP istekleri açar.
- **Neden elendi:** 240 boş IP'de `URLSession` + TLS el sıkışması ağır çalışır; kısa timeout gerçek self-signed NAS'ları kaçırır, uzun timeout taramayı 20+ saniyeye çıkarır ve WebDAV portlarında "sadece port açık" katmanını temiz biçimde ayıramaz.

### Yaklaşım C: Önce Canlı Cihaz Tespiti (`80/443/22`), Sonra Tam Port Taraması *(Elendi)*
- **Yapı:** İlk geçişte IP başına yalnızca 2–3 porta bakıp "canlı cihaz" seçer, diğer portları sadece bu cihazlarda tarar.
- **Neden elendi:** Yalnızca `21` (FTP) veya yalnızca `5005/5006/8080` (Docker WebDAV) portu açık olup `80/443/22` portları kapalı ya da güvenlik duvarında sessiz düşürülen (`DROP`) ev sunucularını tamamen kaçırır.

---

## 5. Kararlaştırılan Mimari ve Davranış

### 5.1. Bileşen Yapısı
Keşif sistemi tek sorumluluk ilkesine göre ayrılmış, protokollerle soyutlanmış (test edilebilir) bileşenlerden oluşur:

1. **`LANInterfaceInspector`:** `getifaddrs` ve `NWPathMonitor` ile aktif yerel IPv4 arayüzünü, `/24` tarama aralığını, Wi-Fi durumunu ve aktif VPN varlığını tespit eder.
2. **`BonjourDiscoveryScanner`:** 5 Bonjour servisini dinler, TXT kayıtlarını okur, bulunan servisleri arka planda IP/port'a çözümler ve Yerel Ağ izin hatalarını (`.waiting`) yakalar.
3. **`TCPPortSweeper` (Aşama 1):** `/24` alt ağdaki 7 hedef portu sınırlı eşzamanlılıkla tarar, ilerleme yüzdesini ve açık `(IP, port)` çiftlerini akıtır.
4. **`ProtocolProbeVerifier` (Aşama 2):** Açık portlarda FTP `220`, SSH `SSH-2.0-` ve WebDAV `OPTIONS`/`PROPFIND` + salt-okunur TLS sertifika güven kontrolünü yürütür.
5. **`DiscoveryAggregator` (`actor`):** Bonjour ve aktif tarama bulgularını IP bazında tekilleştirir, protokol rozetlerini ve güven sırasını hesaplar.
6. **`LocalServerDiscoveryService` (`@MainActor @Observable`):** Üst orkestratör; yaşam döngüsünü (`start` / `stop` / `cancel`), ağ/izin uyarı durumlarını, ilerleme oranını ve tekilleştirilmiş cihaz listesini SwiftUI görünümüne sunar.
7. **`WebDAVServerTrustEvaluator` (Paylaşımlı TOFU Doğrulayıcı):** Gerçek bağlantı aşamasında `WebDAVBackgroundSessionDelegate`, `WebDAVService` ön plan oturumu ve `FilesProvider/RemoteSession` tarafından ortak kullanılan `SecTrust` → TOFU SHA-256 (`WebDAVCertificateStore`) doğrulama katmanı.

### 5.2. Bonjour Yapılandırması ve Servis Tipleri
- `BackupFlow/Info.plist` içindeki `NSBonjourServices` listesi tam olarak şu 5 servisi içerir:
  - `_ftp._tcp` → FTP (varsayılan port `21`)
  - `_sftp-ssh._tcp` → SFTP (varsayılan port `22`, doğrudan SFTP ilanı)
  - `_ssh._tcp` → SFTP hedefi (varsayılan port `22`, **`"SSH/SFTP olası"`** etiketiyle; aynı cihaz hem `_sftp-ssh._tcp` hem `_ssh._tcp` ilan ediyorsa `_sftp-ssh._tcp` baskın gelir ve `"olası"` şerhi kalkar)
  - `_webdav._tcp` → WebDAV HTTP (varsayılan port `80`)
  - `_webdavs._tcp` → WebDAV HTTPS (varsayılan port `443`)
- **TXT Kaydı ve Otomatik Çözümleme:**
  - `NWBrowser.Result.metadata` içindeki Bonjour TXT kaydından `path` anahtarı okunur (ör. `path=/webdav` → `/webdav`).
  - Bulunan her Bonjour servisi kullanıcı tıklamasını beklemeden arka planda kısa zaman aşımıyla (~2.5 sn) IPv4 adresine ve gerçek portuna çözümlenir; böylece aktif taramayla aynı IP satırında birleşir ve cihazın dost adı (ör. `DiskStation`) satır başlığı olarak korunur.
  - `_webdavs._tcp` ile bulunan HTTPS hedeflerinde de sertifika güven durumu kontrol edilerek self-signed ise **"Güvenilmeyen Sertifika"** rozeti eklenir.

### 5.3. Ağ Durumu, `/24` Alt Ağ ve İzin Tespiti
- **Arayüz Seçimi (`getifaddrs`):**
  - `AF_INET`, `IFF_UP` ve `!IFF_LOOPBACK` olan arayüzler incelenir.
  - Yalnızca özel RFC 1918 IPv4 adresine (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`) sahip fiziksel LAN arayüzleri (`en*`, `bridge*`) tarama kaynağı kabul edilir (`169.254.x.x` link-local adresler hariç tutulur).
  - Aktif `utun*` / `ipsec*` / `ppp*` tünel arayüzü varsa `isVPNActive = true` işaretlenir.
  - Fiziksel LAN (`en*`) IPv4 adresi yoksa (yalnızca hücresel `pdp_ip*`, yalnızca VPN veya çevrimdışı): **"Wi-Fi'ye bağlı değil"** uyarısı gösterilir ve aktif TCP taraması başlatılmaz. Fiziksel Wi-Fi varken aynı anda VPN de açıksa tarama Wi-Fi alt ağında çalışır ancak üstte **"VPN aktif — yerel sunuculara erişimi engelleyebilir"** uyarısı gösterilir.
- **`/24` Sınırlandırması ve Akıllı Sıralama:**
  - Ağ maskesi `/24` veya daha genişse (`/16`, `/8`), tarama cihazın kendi `A.B.C.0/24` bloğundaki `1..254` adresleriyle (cihazın kendi IP'si hariç, en fazla 253 IP) sınırlandırılır. Maske `/24`'ten darsa (`/25`..`/30`) yalnızca o alt ağın kullanılabilir host aralığı taranır.
  - **[Uygulayıcı Kararı]** Ev sunucularını ilk yarım saniyede yakalamak için IP tarama sırası önceliklendirilir: önce yaygın sabit IP son ekleri (`.1, .2, .10, .20, .50, .100, .200, .250, .254`) ve cihaz IP'sinin yakın komşuları (`±1..10`), ardından kalan adresler.
- **Yerel Ağ İzni Tespiti:**
  - `NWBrowser` `.waiting(let error)` durumunda `kDNSServiceErr_PolicyDenied (-65570)` dönmesi veya `NWConnection.currentPath?.unsatisfiedReason == .localNetworkDenied` görülmesi halinde `permissionDenied = true` olur, aktif tarama durdurulur ve sheet'in en üstünde `UIApplication.openSettingsURLString` açan **"Ayarlar'a Git"** bandı gösterilir.

### 5.4. Aşama 1 — Aktif TCP Port Süpürmesi
- **Hedef Portlar:** `21` (FTP), `22` (SSH/SFTP), `80`, `443`, `8080`, `5005`, `5006` (WebDAV adayları).
- **Eşzamanlılık ve Zaman Aşımı:** Sabit genişlikli kayan pencere (`TaskGroup`) ile **80 eşzamanlı** (`64–128` bandının ortası) TCP bağlantısı (`NWConnection`) ve bağlantı başına **400 ms** timeout uygulanır.
- Bağlantı `.ready` olur olmaz soket kapatılıp `(ip, port)` çifti Aşama 2 doğrulayıcısına iletilir ve ilerleme sayacı (`completedProbes / totalProbes`) güncellenir.

### 5.5. Aşama 2 — Protokol Doğrulayıcılar ve Keşif TLS Kontrolü
Açık bulunan her `(ip, port)` için (en fazla 16 eşzamanlı doğrulayıcı, prob başına **1.5 sn** timeout):

1. **FTP (`port 21`):**
   - TCP akışından kimlik bilgisi göndermeden ilk satır (en fazla 512 bayt) okunur.
   - Yanıt `"220 "` veya `"220-"` ile başlıyorsa → **`FTP` (Probla Doğrulandı)**.
   - Aksi halde → **`Sadece Port Açık (:21)`**.

2. **SSH / SFTP (`port 22`):**
   - TCP akışından ilk satır (en fazla 256 bayt) okunur.
   - Yanıt `"SSH-2."` (ör. `SSH-2.0-OpenSSH...`) ile başlıyorsa → **`SFTP` (Probla Doğrulandı)** ancak rozet açıkça **`"SSH/SFTP olası"`** olarak etiketlenir (gerçek SFTP alt sistem doğrulaması kullanıcı bağlandığında gerçekleşir).
   - Aksi halde → **`Sadece Port Açık (:22)`**.

3. **WebDAV (`port 80, 443, 8080, 5005, 5006`):**
   - Şema: `443` ve `5006` için `https`, `80`, `8080` ve `5005` için `http`.
   - **[Uygulayıcı Kararı — Nextcloud Doğrudan Yazılabilir Kök Sırası]** Aday yollar sırasıyla şu düzende denenir:
     1. `/`
     2. `/webdav`
     3. `/dav`
     4. `/remote.php/webdav` *(Nextcloud/ownCloud'da URL'ye `<kullanıcı_adı>` eklemeden doğrudan kullanıcının dosyalarına bağlanan uç nokta; `/remote.php/dav` sanal isim alanları döndürüp doğrudan yüklemede 403/405 verebildiği için `/remote.php/webdav` önce denenir)*
     5. `/remote.php/dav`
   - Her aday yol için doğrulama:
     - **Adım 1 (`OPTIONS <yol>`):** Yanıtta `DAV` başlığı mevcutsa → **Kesin WebDAV eşleşmesi**. (`Allow`/`Public` başlığında `PROPFIND` varsa veya `401` dönmüşse Adım 2 ile teyit edilir.)
     - **Adım 2 (`PROPFIND <yol>`, `Depth: 0`):**
       - `207 Multi-Status` dönerse → **Kesin WebDAV eşleşmesi**.
       - `401 Unauthorized` + `WWW-Authenticate` başlığı dönerse → **Olası/Doğrulanmış WebDAV eşleşmesi** (Modem/yazıcı arayüzleri `PROPFIND` karşısında genelde `404`, `405`, `400`, `501` veya `200 HTML` döndürdüğü için elenir).
     - **[Uygulayıcı Kararı — Alt Yol Önceliği]** Kök dizin (`/`) yalnızca `401 + WWW-Authenticate` döndürürken (`DAV:` başlığı yokken), alt yollardan biri (`/webdav`, `/remote.php/webdav` vb.) açıkça `DAV:` başlığı veya `207` döndürüyorsa daha spesifik olan o alt yol seçilir; aksi halde ilk eşleşen yol kaydedilir.
   - Hiçbir yolda WebDAV imzası bulunamazsa bu `(ip, port)` çifti **`Sadece Port Açık`** katmanına düşer (ana listede gizlenir).
   - **Keşif Aşamasında Self-Signed HTTPS Kontrolü:**
     - Prob oturumu `URLSessionConfiguration.ephemeral` kullanır (kimlik bilgisi, çerez, disk önbelleği yok; farklı host'a HTTP yönlendirmesi takip edilmez).
     - `NSURLAuthenticationMethodServerTrust` aşamasında önce `SecTrustEvaluateWithError` çalıştırılır. Sistemce güvenilirse `tlsStatus = .trusted` kaydedilir.
     - Sistem doğrulaması başarısızsa (yerel IP'deki self-signed sertifika), yaprak sertifikanın SHA-256 özeti okunur ve Keychain'e **yazmadan** `WebDAVCertificateStore.shared.storedFingerprint(host:port:)` ile karşılaştırılır:
       - Önceden sabitlenmiş bir özet varsa ve uyuşmuyorsa `tlsStatus = .mismatch` (sertifika değişmiş uyarısı),
       - Önceden sabitlenmiş özetle birebir eşleşiyorsa `tlsStatus = .pinnedTOFU`,
       - Henüz sabitlenmemiş self-signed sertifikalarda `tlsStatus = .untrusted` (**"Güvenilmeyen Sertifika"** rozeti) işaretlenir ve salt-okunur WebDAV başlık kontrolünün tamamlanmasına izin verilir.

### 5.6. Sonuç Birleştirme ve Güven Sıralaması (`DiscoveryAggregator`)
- **Tekilleştirme Anahtarı:** Çözümlenmiş **IPv4 adresi** (ör. `192.168.1.50`). Henüz IPv4'e çözümlenmemiş veya yalnızca `.local` adıyla erişilen Bonjour kayıtları geçici olarak normalize host adıyla tutulur; IPv4 çözümlendiği anda ilgili IP satırıyla birleştirilir.
- **Çoklu Protokol Birleştirme:** Aynı IP'de bulunan farklı protokol/port hedefleri (ör. `FTP :21`, `SSH/SFTP olası :22`, `WebDAV :5006/webdav`) tek bir `DiscoveredHost` satırı altında toplanır. Aynı `(protokol, port)` hem Bonjour hem aktif taramayla bulunursa yüksek güven düzeyi, Bonjour cihaz adı ve tespit edilen WebDAV yolu/TLS durumu birleştirilir.
- **Güven Sırası (Confidence Hierarchy):**
  1. **Katman 1 — Bonjour İlan Etti (`.bonjour`):** Listenin en üstünde, `"Bonjour"` / `"Doğrulandı"` (veya `_ssh._tcp` için `"Bonjour • SSH/SFTP olası"`) işaretiyle gösterilir.
  2. **Katman 2 — Probla Doğrulandı (`.probeVerified`):** Hemen altında; FTP/WebDAV için `"Doğrulandı"`, port 22 SSH banner'ı için `"SSH/SFTP olası"`, self-signed HTTPS WebDAV için ek olarak `"Güvenilmeyen Sertifika"` uyarı rozetiyle gösterilir.
  3. **Katman 3 — Sadece Port Açık (`.portOpenOnly`):** Varsayılan olarak **gizlidir**. Kullanıcı **"Tümünü Göster"** seçeneğini açtığında `"Doğrulanmadı"` etiketiyle görünür.

### 5.7. Kullanıcı Arayüzü (`LocalServerDiscoverySheet`) ve Form Doldurma Akışı

```
┌──────────────────────────────────────────────────────────┐
│  Kapat                 Sunucu Keşfi                  ↻   │
├──────────────────────────────────────────────────────────┤
│  [!] Yerel Ağ izni kapalı. Sunucuları bulmak için...     │ ← (Yalnızca izin reddedildiyse)
│      [ Ayarlar'a Git ]                                   │
│  [!] Wi-Fi'ye bağlı değil / VPN aktif uyarısı            │ ← (Hücresel veya VPN durumunda)
├──────────────────────────────────────────────────────────┤
│  YEREL AĞDAKİ SUNUCULAR              Taranıyor %68 ───   │
│                                                          │
│  DiskStation                          192.168.1.50       │
│  [WebDAV :5006/webdav ✓ ⚠︎Sertifika]  [SSH/SFTP olası :22]│
│                                                          │
│  192.168.1.120                        Nextcloud          │
│  [WebDAV :8080/remote.php/webdav ✓]                      │
│                                                          │
│  ( ) Tümünü Göster (sadece portu açık 4 cihaz)           │
├──────────────────────────────────────────────────────────┤
│  KAYITLI SUNUCU PROFİLLERİ                               │
│  Ev NAS • SFTP • 192.168.1.50:22                     ⬇︎  │
└──────────────────────────────────────────────────────────┘
```

- **Satır ve Rozet Etkileşimi:**
  - Cihazda **tek bir görünür protokol** varsa tüm satıra (veya rozete) dokunmak o hedefi seçer.
  - Cihazda **birden fazla protokol** varsa satır üzerindeki her protokol rozeti doğrudan dokunulabilir bir buton (chip) olarak çalışır; dokunulan rozet seçilir.
- **Form Doldurma (`BackupFormModel`):**
  - Seçim yapıldığında `selectedTarget` ilgili protokole geçer ve sheet kapanır:
    - **FTP:** `ftpHost = host`, `ftpPort = "\(port)"` (kullanıcı adı/parola kullanıcıya kalır).
    - **SFTP:** `sftpHost = host`, `sftpPort = "\(port)"` (kullanıcı adı ve parola/anahtar kullanıcıya kalır).
    - **WebDAV:** `webdavURL = "\(scheme)://\(host)\(matchedPath == "/" ? "" : matchedPath)"`, `webdavPort = "\(port)"` (kullanıcıya yalnızca kullanıcı adı ve parola kalır).
  - Ana `BackupView` ekranındaki manuel sunucu/IP/port/yol metin kutuları ve **"Bağlantıyı Test Et"** düğmesi her zaman doğrudan erişilebilir kalır.

### 5.8. Uçtan Uca Self-Signed WebDAV TOFU Sabitleme Bağlantısı
Keşfedilen (veya elle girilen) self-signed HTTPS WebDAV sunucularına gerçekten bağlanıp yedekleme yapılabilmesi için mevcut `WebDAVCertificateStore` tüm WebDAV bağlantı kanallarına bağlanır:

1. **Ortak TOFU Değerlendirici (`WebDAVServerTrustEvaluator`):**
   - `SecTrustEvaluateWithError` başarılıysa (geçerli CA sertifikası) doğrudan sistem güvenini kullanır.
   - Başarısızsa (self-signed / yerel NAS sertifikası), yaprak sertifikanın SHA-256 parmak izini hesaplar ve `WebDAVCertificateStore.shared.validate(fingerprint:host:port:)` çağırır:
     - İlk kez görülüyorsa Keychain'e TOFU olarak sabitler ve `isNewCertificate = true` + parmak izini bildirir.
     - Daha önce sabitlenen parmak iziyle eşleşiyorsa bağlantıya izin verir.
     - Daha önce sabitlenen parmak izinden **farklıysa** bağlantıyı anında iptal eder (`cancelAuthenticationChallenge`) ve kullanıcıya sertifika uyuşmazlığı hatasını (`WebDAVCertificateError.changedCertificate`) döndürür.
2. **Tüm WebDAV Kanallarında Tutarlılık:**
   - `LocalPackages/FilesProvider` içindeki `RemoteSession` / `WebDAVFileProvider` üzerine opsiyonel bir `serverTrustValidator` kancası eklenerek dizin listeleme (`connect`, `RemoteFolderPicker`, senkronizasyon taraması) TOFU değerlendiricisine bağlanır.
   - `WebDAVService.testConnection` içindeki `URLSession.shared` çağrıları ve `WebDAVBackgroundSessionDelegate` (hiçbir yerde set edilmeyen ölü `WebDAVAllowSelfSigned` `UserDefaults` bayrağı kaldırılarak) aynı TOFU değerlendiricisini kullanır.
3. **Kullanıcıya Parmak İzi Bilgilendirmesi (`BackupView`):**
   - Tıpkı SFTP'deki `newSFTPHostKeyFingerprint` / `showingSFTPHostKeyAlert` akışında olduğu gibi, `Bağlantıyı Test Et` sırasında yeni bir self-signed WebDAV sertifikası ilk kez TOFU ile sabitlendiğinde kullanıcıya SHA-256 sertifika parmak izini gösteren bilgilendirme uyarısı sunulur.

---

## 6. Uygulayıcıya Bırakılan Teknik Kararlar (Left to the Builder)

- Dosya organizasyonu (`BackupFlow/Services/` altında yeni keşif ve WebDAV TOFU yardımcı dosyalarının isimlendirilmesi ve `project.pbxproj` kaydı).
- Eşzamanlı TCP tarama penceresinin tam sabiti (64–128 aralığında kalmak şartıyla, önerilen 80) ve birim testlerinde sahte (mock) ağ katmanının protokol imzaları.
- Protokol chip'lerinin ve uyarı bantlarının `DesignSystem` (`DesignSystem.Colors`, `DashboardTheme` protokol renkleri, `.monospacedDigit()`, `accessibilityReduceMotion`) içindeki görsel bileşen detayları.
- 12 dildeki (`en, de, fr, zh, ja, es, pt, ru, tr, ko, ar, hi`) yeni yerelleştirme anahtarlarının adlandırılması (`backup.discovery.*` ve `webdav.certificate_*` ad alanı altında).
