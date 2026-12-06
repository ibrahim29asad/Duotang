import UIKit

/// An image on the page, in page points, with an optional caption underneath.
struct ImageBox: Codable, Identifiable, Equatable {
    var id = UUID()
    var file: String          // file name in Documents/images
    var x: CGFloat
    var y: CGFloat
    var width: CGFloat
    var height: CGFloat
    var caption = ""

    static let captionGap: CGFloat = 4
    static let captionHeight: CGFloat = 28
    static let captionFont = UIFont.italicSystemFont(ofSize: 15)

    var imageRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    var captionRect: CGRect {
        CGRect(x: x, y: y + height + Self.captionGap, width: width, height: Self.captionHeight)
    }
    /// Image plus its caption line (if it has one).
    var fullRect: CGRect {
        caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? imageRect : imageRect.union(captionRect)
    }
}

/// Saves picked images as JPEGs in the app's Documents/images folder.
enum ImageStore {
    static let folder: URL = {
        let url = AppFolders.root.appendingPathComponent("images", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private static let cache = NSCache<NSString, UIImage>()

    static func url(_ file: String) -> URL { folder.appendingPathComponent(file) }

    /// Shrinks big photos (longest side 2000 px) and saves them. Returns the file name.
    static func save(_ image: UIImage) -> String? {
        let maxSide: CGFloat = 2000
        let px = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let shrink = min(1, maxSide / max(px.width, px.height))
        let target = CGSize(width: (px.width * shrink).rounded(), height: (px.height * shrink).rounded())

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        guard let data = resized.jpegData(compressionQuality: 0.85) else { return nil }
        let name = "img-\(UUID().uuidString.prefix(8)).jpg"
        do {
            try data.write(to: url(name), options: .atomic)
            cache.setObject(resized, forKey: name as NSString)
            return name
        } catch {
            return nil
        }
    }

    static func load(_ file: String) -> UIImage? {
        if let hit = cache.object(forKey: file as NSString) { return hit }
        guard let image = UIImage(contentsOfFile: url(file).path) else { return nil }
        cache.setObject(image, forKey: file as NSString)
        return image
    }

    /// Copies an image file under a new name (pasted images get their own file).
    static func duplicate(_ file: String) -> String? {
        let name = "img-\(UUID().uuidString.prefix(8)).jpg"
        do {
            try FileManager.default.copyItem(at: url(file), to: url(name))
            return name
        } catch {
            return nil
        }
    }

    static func delete(_ file: String) {
        cache.removeObject(forKey: file as NSString)
        try? FileManager.default.removeItem(at: url(file))
    }
}

/// An image on the canvas. In Text & images mode it gets a purple dashed frame, a move handle
/// (top-right, or drag the picture), a resize handle (bottom-right corner, keeps the shape),
/// a delete button (top-left) and a caption field underneath.
final class ImageBoxView: UIView, UITextFieldDelegate {
    var onChanged: ((ImageBox) -> Void)?
    var onDelete: (() -> Void)?

    private(set) var box = ImageBox(file: "", x: 0, y: 0, width: 100, height: 100)
    private var zoom: CGFloat = 1
    private var editingMode = false
    private var dragging = false
    private var resizing = false
    private var startOrigin: CGPoint = .zero
    private var startSize: CGSize = .zero

    private let imageView: UIImageView = {
        let v = UIImageView()
        v.contentMode = .scaleAspectFill
        v.clipsToBounds = true
        v.layer.cornerRadius = 4
        v.isUserInteractionEnabled = true
        return v
    }()

    private let captionField: UITextField = {
        let f = UITextField()
        f.textAlignment = .center
        f.placeholder = "Add a caption (figure name or title)"
        f.returnKeyType = .done
        f.borderStyle = .none
        return f
    }()

    private let border: CAShapeLayer = {
        let l = CAShapeLayer()
        l.fillColor = nil
        l.strokeColor = PenBar.nyuPurple.cgColor
        l.lineWidth = 1.5
        l.lineDashPattern = [6, 4]
        return l
    }()

    private lazy var moveHandle = handle("arrow.up.and.down.and.arrow.left.and.right")
    private lazy var sizeHandle = handle("arrow.up.left.and.arrow.down.right")
    private lazy var deleteButton = handle("xmark")

    /// Image + caption area, in page points.
    var pageRect: CGRect {
        showsCaption ? box.imageRect.union(box.captionRect) : box.imageRect
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(imageView)
        addSubview(captionField)
        layer.addSublayer(border)
        addSubview(moveHandle)
        addSubview(sizeHandle)
        addSubview(deleteButton)

        captionField.delegate = self
        captionField.addTarget(self, action: #selector(captionChanged), for: .editingChanged)
        moveHandle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(drag(_:))))
        imageView.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(drag(_:))))
        sizeHandle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(resize(_:))))
        deleteButton.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(deleteTapped)))
        setEditing(false)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func handle(_ symbol: String) -> UIImageView {
        let v = UIImageView(image: UIImage(systemName: symbol))
        v.tintColor = .white
        v.backgroundColor = PenBar.nyuPurple
        v.contentMode = .center
        v.layer.cornerRadius = 13
        v.isUserInteractionEnabled = true
        return v
    }

    // MARK: Updating from the store

    func apply(_ b: ImageBox, zoom z: CGFloat, captionColor: UIColor, moveIt: Bool) {
        var next = b
        if dragging || !moveIt { next.x = box.x; next.y = box.y }
        if resizing { next.width = box.width; next.height = box.height }
        if next.file != box.file || imageView.image == nil { imageView.image = ImageStore.load(next.file) }
        box = next
        if !captionField.isFirstResponder, captionField.text != b.caption { captionField.text = b.caption }
        captionField.textColor = captionColor
        setZoom(z)
    }

    func setZoom(_ z: CGFloat) {
        zoom = z
        captionField.font = ImageBox.captionFont.withSize(ImageBox.captionFont.pointSize * z)
        layoutBox()
    }

    func setEditing(_ on: Bool) {
        editingMode = on
        isUserInteractionEnabled = on            // otherwise the Pencil writes straight over it
        captionField.isEnabled = on
        moveHandle.isHidden = !on
        sizeHandle.isHidden = !on
        deleteButton.isHidden = !on
        border.isHidden = !on
        if !on { captionField.resignFirstResponder() }
        layoutBox()
    }

    func move(by d: CGPoint) {
        box.x += d.x
        box.y += d.y
        layoutBox()
    }

    private var showsCaption: Bool {
        editingMode || !(captionField.text ?? "").trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func layoutBox() {
        let z = zoom
        let capH = showsCaption ? ImageBox.captionGap + ImageBox.captionHeight : 0
        frame = CGRect(x: box.x * z, y: box.y * z, width: box.width * z, height: (box.height + capH) * z)
        imageView.frame = CGRect(x: 0, y: 0, width: box.width * z, height: box.height * z)
        captionField.frame = CGRect(x: 0, y: (box.height + ImageBox.captionGap) * z,
                                    width: box.width * z, height: ImageBox.captionHeight * z)
        captionField.isHidden = !showsCaption
        border.path = UIBezierPath(roundedRect: bounds.insetBy(dx: -3, dy: -3), cornerRadius: 8).cgPath
        moveHandle.frame = CGRect(x: bounds.maxX - 13, y: -13, width: 26, height: 26)
        sizeHandle.frame = CGRect(x: imageView.frame.maxX - 13, y: imageView.frame.maxY - 13, width: 26, height: 26)
        deleteButton.frame = CGRect(x: -13, y: -13, width: 26, height: 26)
    }

    // The handles stick out past the edges; let them receive touches.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if super.point(inside: point, with: event) { return true }
        guard editingMode else { return false }
        return [moveHandle, sizeHandle, deleteButton].contains { $0.frame.insetBy(dx: -8, dy: -8).contains(point) }
    }

    // MARK: Gestures

    @objc private func drag(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: superview)
        switch g.state {
        case .began:
            dragging = true
            startOrigin = CGPoint(x: box.x, y: box.y)
        case .changed:
            box.x = startOrigin.x + t.x / zoom
            box.y = startOrigin.y + t.y / zoom
            layoutBox()
        case .ended, .cancelled:
            dragging = false
            onChanged?(box)
        default:
            break
        }
    }

    @objc private func resize(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: superview)
        switch g.state {
        case .began:
            resizing = true
            startSize = CGSize(width: box.width, height: box.height)
        case .changed:
            let aspect = startSize.height / max(startSize.width, 1)
            box.width = max(60, startSize.width + t.x / zoom)
            box.height = box.width * aspect
            layoutBox()
        case .ended, .cancelled:
            resizing = false
            onChanged?(box)
        default:
            break
        }
    }

    @objc private func deleteTapped() { onDelete?() }

    @objc private func captionChanged() {
        box.caption = captionField.text ?? ""
        onChanged?(box)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }
}
