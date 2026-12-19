import SwiftUI
import UIKit

// MARK: - Foto en la portada del cuaderno

/// Las fotos de portada viven en su propia carpeta (`covers`), aparte de las plantillas.
private let coverCache = NSCache<NSString, UIImage>()

extension LibraryStore {
    private var coversURL: URL { folder.appendingPathComponent("covers", isDirectory: true) }

    /// La foto de portada guardada con ese nombre.
    func coverPhoto(_ name: String) -> UIImage? {
        if let cached = coverCache.object(forKey: name as NSString) { return cached }
        guard let image = UIImage(contentsOfFile: coversURL.appendingPathComponent(name).path) else { return nil }
        coverCache.setObject(image, forKey: name as NSString)
        return image
    }

    /// Pone (o quita, si `image` es nil) la foto de la portada de un cuaderno.
    func setCoverPhoto(_ image: UIImage?, notebook id: UUID) {
        guard let index = notebooks.firstIndex(where: { $0.id == id }) else { return }
        let fm = FileManager.default
        var newName: String?
        if let image {
            // Con 1000 puntos de lado sobra para una portada de estantería, y pesa poco.
            let small = image.downscaled(maxDimension: 1000)
            guard let data = small.jpegData(compressionQuality: 0.85) else { return }
            try? fm.createDirectory(at: coversURL, withIntermediateDirectories: true)
            let name = UUID().uuidString + ".jpg"
            do { try data.write(to: coversURL.appendingPathComponent(name), options: .atomic) } catch { return }
            newName = name
        }
        if let old = notebooks[index].coverImage {
            try? fm.removeItem(at: coversURL.appendingPathComponent(old))
            coverCache.removeObject(forKey: old as NSString)
        }
        notebooks[index].coverImage = newName
    }
}
