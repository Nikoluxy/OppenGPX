[English](README.md) | **Türkçe**

# ÖppenGPX

ÖppenGPX, bir şekli rotaya dönüştüren bir Mac uygulamasıdır. Bir şekil çiz, hazır bir şablon seç ya da bir kelime yaz,
Türkiye'nin 81 ilinden birini seç; uygulama o ilin yollarında şeklini en iyi izleyen rotaları arar. En fazla beş rotayı
puanı ve gerçek uzunluğuyla harita üzerinde gösterir ve seçtiğin rotayı saatin ya da bisiklet bilgisayarın için GPX dosyası
olarak kaydeder. Rotalar koşu, yürüyüş ya da bisiklet için olabilir.

![Sonuç ekranı: İstanbul'da çizilmiş bir kalbi izleyen beş rota](docs/images/results.png)

Uygulama tamamen çevrimdışı çalışır. Ağ erişimi yoktur, konum izni istemez, hesap gerektirmez ve izleme yapmaz. Haritalar,
uygulamanın içinde gelen ve OpenStreetMap'ten alınan yol verisinden çizilir.

Yola çıkmadan önce bilmen gerekenler:

- Rota sokakları izler; bu yüzden şeklin birebir kopyası olmaz. Yolların seyrek olduğu yerlerde hiç iyi eşleşme çıkmayabilir.
- Bir kelimenin rotası, altında harfler çizili olmadan çoğu zaman zor okunur.
- Yol verisinde yükseklik, trafik ya da kapalı yol bilgisi yoktur. Bir rotayı izlemeden önce kontrol et.

## Kurulum

macOS 14 veya üzeri gerekir. Uygulama Apple silicon ve Intel Mac'ler için derlenmiştir; macOS 27 yüklü Apple silicon
üzerinde geliştirilip test edilmiştir. Başka bir ortamda bir sorunla karşılaşırsan lütfen bildir.

1. [Sürümler sayfasındaki](https://github.com/Nikoluxy/OppenGPX/releases) `v…` etiketli en son sürümden
   `OppenGPX-<version>-macOS.zip` dosyasını indir. (`data-…` etiketli sürümler geliştiriciler için yol verisini içerir.)
2. Zip'i aç ve `OppenGPX.app` uygulamasını Uygulamalar klasörüne taşı.

İndirme yaklaşık 180 MB'tır; uygulama diskte yaklaşık 350 MB yer kaplar. 81 ilin tamamı içindedir.

## İlk açılış

macOS ilk açılışta bir uyarı gösterir, çünkü uygulama Apple onaylı (notarized) değildir: projenin ücretli Apple Developer
üyeliği yoktur, bu yüzden uygulama Developer ID olmadan imzalanmıştır ve Apple tarafından denetlenmemiştir.

- **macOS 15 ve üzeri:** uygulamayı açıp uyarıyı kapat. Ardından Sistem Ayarları > Gizlilik ve Güvenlik bölümüne gidip
  ÖppenGPX ile ilgili iletinin yanındaki "Yine de Aç" düğmesine tıkla.
- **macOS 14:** uygulamaya Control tuşuyla tıklayıp Aç'ı seç.

İndirme işaretini Terminal'de de kaldırabilirsin:

```bash
xattr -dr com.apple.quarantine /Applications/OppenGPX.app
```

Kaynaktan kendin derlediğin uygulama bu uyarıyı göstermez.

## Lisans

- **Kod:** GNU Genel Kamu Lisansı, sürüm 3 ya da (tercihine bağlı olarak) sonraki herhangi bir sürüm (GPL-3.0-or-later). Bkz.
  `LICENSE`.
- **Yol verisi:** il paketleri ve `provinces.json`, OpenStreetMap'in türetilmiş bir veri tabanıdır ve Open Database License
  (ODbL) 1.0 altındadır. Bkz. `LICENSES/ODbL-1.0.txt` ve `NOTICE`.

Yol ve sınır verisi © [OpenStreetMap contributors](https://www.openstreetmap.org/copyright). Uygulama her iki lisansı, veri
sürümünü ve OpenStreetMap anlık görüntüsünün tarihini Hakkında penceresinde gösterir.

## Kaynaktan derleme

### Gereksinimler

- Xcode 27.2 veya üzeri; Xcode'un kendisi de yeni bir macOS ister. Proje, Xcode'un metin tabanlı proje biçimini
  (`project.xcproj`) kullanır; eski sürümler bunu açamaz. Derlediğin uygulama macOS 14 veya üzerinde çalışır.
- Yol verisi için yaklaşık 350 MB disk alanı, ayrıca derleme çıktıları için yer.

### 1. Yol verisini edin

Uygulama, `OppenGPX/Resources/Routing/` içinde 81 il paketi ister (343 MB). Paketler depoda yer almaz; her paket için bir
SHA-256 içeren bildirimleri `provinces.json` depodadır.

**İndir** (önerilen). Betik, `Tools/packs-release.conf` içinde adı geçen arşivi indirir, her paketi `provinces.json`'a göre
doğrular ve kurar:

```bash
Tools/fetch_packs.sh
```

Arşiv zaten elindeyse `Tools/fetch_packs.sh --file <archive>` komutunu çalıştır.

**Ya da OpenStreetMap'ten yeniden üret.** Bunun için `osmium-tool`, `shapely` ve `numpy` yüklü Python 3, kaynak çıktı için
yaklaşık 650 MB ve ara dosyalar için yaklaşık 3 GB gerekir. Aynı kaynak dosya ve aynı araç sürümleriyle paketler,
yayımlananlarla bayt bayt aynı çıkar.

1. Kaynak çıktıyı `Tools/data/` içine koy. Dosya `turkey-261108.osm.pbf` (OpenStreetMap'in 2026-11-08 anlık görüntüsü),
   adres: [Geofabrik](https://download.geofabrik.de/europe/turkey.html). Geofabrik tarihli dosyaları sonsuza dek tutmaz;
   kendi kopyanı sakla.
2. Araçları yükle (çalıştığı bilinen sürümler: Python 3.14.7, shapely 2.2.0, numpy 2.5.4, osmium-tool 1.19.1):

   ```bash
   brew install osmium-tool
   ```

   ```bash
   python3 -m venv Tools/.venv
   ```

   ```bash
   Tools/.venv/bin/pip install shapely numpy
   ```

3. Bütün illeri beşer beşer üret. Parametreler sırasıyla bir geçici klasör, veri sürümü ve iş sayısıdır:

   ```bash
   Tools/build_all.sh /tmp/ogpx-build 2026-12-06 5
   ```

Derleme ara dosyalarını `Tools/data/work/` içinde tutar ve yeniden kullanır; kaynak dosyayı değiştirdikten sonra bu klasörü
sil. `build_all.sh` her zaman `Tools/data/turkey-261108.osm.pbf` dosyasını okur. Başka bir çıktı için her ili
`Tools/.venv/bin/python Tools/build_graph.py --province <plate> --pbf <file> --data-version <YYYY-MM-DD>` ile üret.

### 2. Uygulamayı derle

`OppenGPX.xcodeproj` dosyasını Xcode'da açıp `OppenGPX` şemasını çalıştır ya da komut satırını kullan:

```bash
xcodebuild -project OppenGPX.xcodeproj -scheme OppenGPX -configuration Release -destination 'platform=macOS' build
```

Bir değişikliği test etmek ya da uygulamayı paketlemek için `CONTRIBUTING.tr.md` dosyasına bak.

## Proje yapısı

| Yol | İçerik |
|---|---|
| `OppenGPX/` | uygulama: `Core/` (rota arama, şekil eşleştirme, metin), `State/` (arayüz durumu), `Features/` (SwiftUI görünümleri), `DesignSystem/`, `Resources/` (metinler, yasal belgeler, yol verisi) |
| `OppenGPX.xcodeproj` | Xcode projesi; paylaşılan şema `OppenGPX` |
| `Tools/` | veri hattı, veri arşivi ve uygulama sürümü betikleri, kalite kapısı ve testler |
| `docs/` | teknik başvuru (İngilizce) |

Teknik başvuru:

- `docs/ARCHITECTURE.md`: uygulamanın katmanları, veri akışı ve harita çizimi;
- `docs/OGPX-FORMAT.md`: il paketi biçimi;
- `docs/ROUTING.md`: rota arama motoru;
- `docs/SHAPE-MATCHING.md`: bir şeklin rotalara nasıl dönüştüğü;
- `docs/TEXT-MODE.md`: bir kelimenin şekle nasıl dönüştüğü.

## Kaynaklar

Yol verisi [OpenStreetMap](https://www.openstreetmap.org/copyright)'ten,
[Geofabrik](https://download.geofabrik.de/europe/turkey.html) aracılığıyla gelir. Veri hattı
[osmium-tool](https://osmcode.org/osmium-tool/), [Shapely](https://shapely.readthedocs.io/) ve [NumPy](https://numpy.org/)
kullanır; bunların hiçbiri uygulamanın parçası değildir.
