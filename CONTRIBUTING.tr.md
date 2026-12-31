[English](CONTRIBUTING.md) | **Türkçe**

# ÖppenGPX'e katkıda bulunmak

Yardım etmek istediğin için teşekkürler. Bu sayfa bir değişikliğin nasıl denetleneceğini, projenin bağlı kaldığı kuralları ve
uygulamanın nasıl paketleneceğini anlatır. Kod GPL-3.0-or-later lisansı altındadır (`LICENSE`); katkıda bulunarak katkının
aynı lisansla dağıtılmasını kabul etmiş olursun. Yol verisi ayrı bir eserdir ve ODbL altındadır (bkz. `NOTICE`).

## Kurulum

`README.tr.md` dosyasındaki "Kaynaktan derleme" bölümünü izle: Xcode 27.2 veya üzeri ve 81 il paketi gerekir. Python testleri
ayrıca `Tools/.venv` ister. Ardından kalite kapısını çalıştır:

```bash
Tools/check.sh
```

## Bir değişikliği denetlemek

`Tools/check.sh` uygulamayı sıfır uyarıyla derler, hızlı Swift testlerini çalıştırır, `Tools/` içindeki her Swift aracının tür
denetimini yapar, uygulama kaynaklarını yasaklı kalıplar için tarar, veri boyutunu denetler ve uygulamaya eklenen lisans
metinlerini asıllarıyla karşılaştırır ve bir dosyada köken meta verisi (C2PA bildirimi ya da üretici etiketi) varsa hata verir.
Birkaç dakika sürer.

Değişikliğin rota aramayı, eşleştirmeyi, metin modunu ya da veriyi etkiliyorsa tam kapıyı da çalıştır. Bu, hata ayıklama
kodunun derlenmediğini kanıtlayan bir Release derlemesini, 81 ilin tamamında Swift testlerini ve Python testlerini ekler:

```bash
Tools/check.sh --full
```

Hiçbir rotayı değiştirmemesi gereken bir değişiklik (yeniden düzenleme) başka bir Git revizyonuna karşı denetlenebilir. Betik
sabit bir arama kümesini ikisiyle de çalıştırır, rotaları ve puanları bayt bayt karşılaştırır:

```bash
Tools/route_identity.sh main
```

### Testleri elle çalıştırmak

Swift testleri `swiftc` ile derlenir. İkili dosyayı projenin içine değil, geçici bir klasöre koy:

```bash
swiftc -O -swift-version 6 -warnings-as-errors OppenGPX/Core/Routing/*.swift OppenGPX/Core/Geometry/*.swift OppenGPX/Core/ShapeMatching/*.swift OppenGPX/Core/TextShape/*.swift OppenGPX/State/*.swift Tools/tests/swift/*.swift -o /tmp/ogpx-tests
```

```bash
/tmp/ogpx-tests --quick OppenGPX/Resources/Routing
```

`--quick` olmadan 81 ilin tamamında tam takım çalışır; `--ui-only` yalnızca arayüz durumu testlerini çalıştırır.

Python testleri:

```bash
OGPX_ROUTING_DIR=OppenGPX/Resources/Routing Tools/.venv/bin/python -m unittest Tools/tests/python/test_pipeline.py
```

Çoğu, `Tools/build_graph.py`'nin bir paket üretirken oluşturduğu `Tools/data/work/tr-XX-control.geojson` çalışma dosyalarını
da ister. Bu dosyalar yoksa 36 testin 26'sı atlanır; bu yüzden temiz bir klonda geçen bir çalıştırma onları kapsamaz.

## Proje kuralları

- **Çevrimdışı.** Uygulamanın ağ erişimi yoktur: App Sandbox açık, giden ağ kapalı; ağ kodu, analitik, telemetri ve hesap yok.
- **Konum yok, MapKit yok.** Harita, paketlerdeki veriden SwiftUI `Canvas` ile çizilir.
- **Üçüncü taraf paket yok.** Uygulama Apple çerçevelerini ve Swift standart kütüphanesini kullanır. Araçlar Python standart
  kütüphanesini, `shapely`, `numpy` ve `osmium-tool`'u kullanır.
- **Tüm yol verisi uygulamanın içindedir.** 81 paket yolları ve il sınırlarını içerir. Toplam boyutun üst sınırı 400 MB, hedefi
  350 MB veya altıdır. Kayıpsız küçültmeleri tercih et; kayıplı olanı önermeden önce ayrıca ölç.
- **Tek sınır kaynağı.** Bütün il sınırları OpenStreetMap `admin_level=4` verisinden gelir; il bazında farklı kaynak karıştırılmaz.
- **Yalnızca rota.** GPX dışa aktarımı zaman damgasız bir GPX 1.1 izidir: `<time>` öğesi, etkinlik modu ve başlangıç saati yoktur.
- **Üründe hata ayıklama çıktısı yok.** `print`, `debugPrint`, `dump`, `NSLog` ve standart çıktıya ya da hataya yazma yalnızca
  Debug derlemelerinde derlenen `OppenGPX/Features/Debug/` içinde serbesttir. Release derlemesi bir veri sorununu türü ve dosya
  adıyla anlatır; asla bir yol ya da ham sistem metni göstermez (`OppenGPX/State/DataProblem.swift`).
- **Türkçe ve İngilizce.** Her arayüz metni `OppenGPX/Resources/Localizable.xcstrings` içinde iki dilde yer alır. Kaynak dil
  `en`'dir; Türkçeyi önce yaz, İngilizceyi doğal tut.
- **Atıf.** OpenStreetMap atfı, veri sürümüyle birlikte haritalarda ve Hakkında ekranında görünür kalır.

Ağ, konum ve hata ayıklama çıktısı kurallarını `Tools/check.sh` denetler.

## Gelenekler

- **Testler kodla birlikte gelir**: `Tools/tests/swift/` (durum, eşleştirme, rota arama) ya da `Tools/tests/python/` (veri
  hattı). Katı eşzamanlılıkla Swift 6, derleyici uyarısı yok.
- **Rota kalitesi önce gelir.** Bir değişiklik rotaları kötüleştirmemeli, yeniden düzenleme ise hiçbir rotayı ya da puanı
  değiştirmemelidir (`Tools/route_identity.sh`).
- **Optimize etmeden önce ölç** ve her sayının yanında tam komutu ver.
- **Katmanlar.** `OppenGPX/Core/` arayüz kodu içermez. `OppenGPX/State/` SwiftUI ve AppKit kullanmaz; böylece düz `swiftc`
  testleri onu derleyebilir. `OppenGPX/Features/` ince SwiftUI görünümlerini barındırır. Renkler
  `DesignSystem/Theme.swift` dosyasından gelir. Ayrıntılar `docs/ARCHITECTURE.md` içindedir.
- **Yorumlar nedenini söyler**: bariz olmayan bir değerin gerekçesini sade bir dille yazar.
- **Yollar proje göreli yazılır**: betiklerde, belgelerde ve proje ayarlarında.
- **Belgeler, anlattıkları davranışla birlikte değişir**: `docs/ARCHITECTURE.md`, `docs/OGPX-FORMAT.md`, `docs/ROUTING.md`,
  `docs/SHAPE-MATCHING.md` ve `docs/TEXT-MODE.md`. `README.md` ya da `CONTRIBUTING.md` üzerindeki bir değişiklik, aynı
  değişiklikte Türkçe çevirisine de işlenir.

## Veri değişiklikleri

Paketler üretilir, asla elle düzenlenmez. `Tools/build_graph.py` içinde paket baytlarını değiştiren bir değişiklik yeni bir
biçim sürümü ya da veri sürümü gerektirir: önce bir issue aç. İki derlemeyi bölüm bölüm karşılaştırmak için:

```bash
Tools/.venv/bin/python Tools/compare_packs.py <old directory> <new directory>
```

Yeni bir paket kümesi yayımlamak için `Tools/make_packs_archive.sh`, `Tools/fetch_packs.sh`'in kurduğu arşivi üretir.

## Uygulamayı yayımlama

81 paketi kurulu temiz bir kopyada:

```bash
Tools/make_app_release.sh
```

Betik, Developer ID olmadan imzalanmış bir Release uygulaması derler, onu doğrular (imza, ağ erişimi olmayan sandbox,
mimariler, her paket, hata ayıklama kodu yok, yerel yol yok) ve `Tools/data/dist/` içine iki dosya yazar:

- `OppenGPX-<version>-macOS.zip`: uygulama;
- `OppenGPX-<version>-macOS.zip.sha256`: SHA-256 değeri.

İkisi de sürüme eklenir. Derleme klasörünü saklamak, örneğin çıktıları incelemek için `--keep-build <dir>` ver.

## Değişiklik göndermek

Değişikliği küçük ve odaklı tut, ne yaptığını ve nedenini yaz, `Tools/check.sh` çıktısını ekle (geçerli olduğunda `--full` ile).
Paketleri, `Tools/data/` klasörünü, derleme çıktılarını ya da kişisel yolları commit'leme.
