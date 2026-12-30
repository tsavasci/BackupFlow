---
name: pre-release-audit
description: >-
  Use this skill whenever preparing a new release, submitting to App Store Connect / TestFlight,
  running pre-release checks, validating 100% localization across 12 languages,
  verifying core engine revisions, scanning UI layout truncation, auditing Pro/StoreKit monetization,
  or generating the final 'v{VERSION} pre release report.md'.
---

# Pre-Release Audit Skill (Yayın Öncesi Son Kontrol)

Bu yetenek (skill), BackupFlow projesinde yeni bir sürüm App Store Connect veya TestFlight'a gönderilmeden önce **tüm teknik, ticari, yerelleştirme ve görsel riskleri sıfıra indirmek** amacıyla kullanılır.

---

## 6 Temel Zorunlu Denetim Boyutu

### 1. Uygulama Ana Motorlarının Çalışma Mantığı & Regresyon Testi
- **Kapsam:** `WebDAVSyncEngine`, `WebDAVService`, `SFTPSyncEngine`, `SFTPService`, `FTPSyncEngine`, `FTPService`, `BackupScheduler`, `SmartRestoreEngine`.
- **Kural:** Son commit'lerde veya `origin/main` farkında bu dosyalarda bir değişiklik yapılmışsa, ilgili birim testleri (`BackupFlowTests`) mutlak surette koşturulmalı ve `BUILD SUCCEEDED` / `TEST SUCCEEDED` doğrulaması yapılmalıdır.

### 2. Tüm Ekranların 13 Dilde Fonksiyonel & Çeviri Kontrolü
- **Kapsam:** 13 desteklenen dil (`tr`, `en`, `de`, `fr`, `es`, `pt`, `ru`, `ja`, `ko`, `zh`, `zh-Hant`, `ar`, `hi`).
- **Kural:** Swift dosyalarındaki tüm `.localized` ve `.localized(with:)` çağrıları ile 13 dildeki `Localizable.strings` ve `InfoPlist.strings` dosyaları taranır. **Tek bir eksik anahtar (missing key) veya syntax hatası dahi varsa yayın DURDURULUR.**

### 3. Yenilikler & Tanıtım Merkezi, Sürüm Eşitliği ve Eski Metin/Marka Taraması
- **Kapsam:** `OnboardingView.swift`, `BackupFlow.xcodeproj/project.pbxproj` ve tüm `*.lproj/Localizable.strings` dosyaları.
- **Kural:**
  - `project.pbxproj` içindeki tüm target'ların (`BackupFlow`, `BackupFlowWidgets`, `BackupFlowTests`, `BackupFlowUITests`) `MARKETING_VERSION` ve `CURRENT_PROJECT_VERSION` değerleri birebir eşit olmalıdır (uyuşmazlık 🔴 Blocker'dır).
  - `OnboardingView.currentOnboardingVersion` güncel `MARKETING_VERSION` ile eşleşmelidir ve `OnboardingView.swift` görsel önizlemeleri gerçek uygulamanın `BF` tasarım sistemi (`BF.bg`, `BF.surface`, `BF.accent`, `Chart`/`BarMark`, `TaskRow`) ile çizilmelidir; eski `TelemetryRingGauge`, `TelemetrySparklineView`, `TelemetrySignalBars`, `.telemetryCard` veya `mintNeon` kullanımları 🔴 Blocker'dır.
  - Tüm dil dosyalarında kaldırılmış eski UI/marka ifadeleri (`Cyber-Telemetry`, `cam kokpit`, `glass cockpit`, `sağlık halkası`, `health ring` vb.) veya eski sürüm etiketleri (`v6.x` gibi güncel olmayan `vX.Y`) kalmışsa 🔴 Blocker olarak raporlanır.

### 4. Metin Yerleşimleri ve Görsel Taşma / Kırpılma (Truncation)
- **Kapsam:** NavigationTitle, butonlar ve form kartları.
- **Kural:** Almanca ve Rusça gibi uzun metinli diller ile Arapça gibi sağdan sola (RTL) dillerde `...` ile kesilen başlıklar veya buton taşmaları taranır. Gerekirse simülatör / preview ile görsel kontrol yapılır ve `displayMode(.inline)` veya `.lineLimit()` tavsiyesi verilir.

### 5. İş Modeli Güvenliği (Tek Seferlik Peşin Satın Alım • Paid Upfront Lifetime)
- **Kapsam:** Kod tabanının tamamı.
- **Kural:** BackupFlow saf **Tek Seferlik Peşin Satın Alım (Paid Upfront Lifetime)** modelindedir. Kod tabanında StoreKit/IAP, Paywall veya dosya aktarım kotası (`ProEntitlementManager`, `BackupQuotaManager`, `PaywallView`) bulunmadığı ve tüm özelliklerin sınırsız açık olduğu doğrulanır.

### 6. ASO, App Store Pazarlama Metinleri & Yeni Özellik Eşleşmesi
- **Kapsam:** `ASO_AND_MARKETING_PACK.md`, `BackupFlow/Views/Onboarding/OnboardingView.swift`.
- **Kural:**
  - `ASO_AND_MARKETING_PACK.md` içindeki **13 dilin tamamında** (`en-US`, `tr`, `de-DE`, `fr-FR`, `es-ES`, `pt-BR`, `ru`, `ar-SA`, `hi`, `ja`, `ko`, `zh-Hans`, `zh-Hant`) ve topluluk duyuru metinlerinde (Bölüm 14) sürümde eklenen tüm kullanıcıya dönük yeni özelliklerin **Promotional Text**, **What's New**, **Description** ve **Keywords** alanlarına işlendiği doğrulanır.
  - App Store karakter sınırları kontrol edilir: `App Name ≤ 30`, `Subtitle ≤ 30`, `Keywords ≤ 100`, `Promotional Text ≤ 170`.
  - `OnboardingView.swift` dosyasının yalnızca sürüm numarası eşitliği (`currentOnboardingVersion`) değil, ilgili sürümde eklenen **majör yeni özelliklerin tanıtım kartlarını/slaytını** da içerdiği doğrulanır.
  - Yeni özellikler `ASO_AND_MARKETING_PACK.md` veya `OnboardingView.swift` içine eklenmemişse rapor mutlaka 🟡 **Uyarı** (veya App Store gönderimi öncesinde 🔴 **Blocker**) olarak işaretlenir.

---

## Otomatik Denetim Betiğini Çalıştırma

Skill bünyesinde yer alan entegre betik tüm projeyi saniyeler içinde tarar ve otomatik rapor üretir:

```bash
python3 /Users/tamersavasci/Documents/BackupFlow/.agents/skills/pre-release-audit/scripts/run_pre_release_audit.py
```

Bu betik otomatik olarak:
1. `MARKETING_VERSION` ve `CURRENT_PROJECT_VERSION` değerlerini okur.
2. `PrivacyInfo.xcprivacy` ve `Info.plist` izin bildirimlerini inceler.
3. 12 dilde 400+ anahtarı tarayıp `plutil -lint` ile syntax denetimi yapar.
4. UI başlık uzunluklarını ve kırpılma risklerini kontrol eder.
5. ProEntitlementManager StoreKit 2 lisans güvenliğini denetler.
6. `xcodebuild -configuration Release` derlemesini koşturur.
7. Proje kök dizinine **`v{VERSION} pre release report.md`** dosyasını oluşturur.

---

## Rapor Biçimi ve Standartları

Üretilen raporda (`v{VERSION} pre release report.md`) her madde aşağıdaki katı göstergelerle belirtilir:

- 🟢 **Yeşil Tik (`Sorun bulunamadı`):** İlgili alanda hiçbir hata, eksik key veya güvenlik riski yoktur.
- 🟡 **Sarı Nokta (`Minör Hata / Tavsiye`):** *"..... nın düzeltilmesi tavsiye edilir. Bu durum ... koşulunda ..... hatasına sebep olabilir"* formatında sunulur.
- 🔴 **Kırmızı X (`Kritik Hata / Engel`):** *"...... da ...... hatası tespit edildi"* veya *"........da ...... eksik olduğu görüldü"* formatında net blocker bildirilir.
