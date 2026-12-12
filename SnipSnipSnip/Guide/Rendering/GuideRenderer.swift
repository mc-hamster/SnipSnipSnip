import AppKit
import CoreGraphics
import CoreImage
import CoreText
import Foundation

nonisolated struct GuideRenderedCard {
    let image: CGImage
    let logicalSize: CGSize
    /// Screenshot placement in top-left card coordinates, independent of raster cap.
    let screenshotRect: CGRect
}

nonisolated enum GuideRenderer {
    private static let maskContext = CIContext()

    /// Mask original pixels before a crop, filter, or presentation can move or sample them.
    private static func maskedSource(_ image: CGImage, session: GuideStepSession) -> CGImage? {
        guard !session.redactions.isEmpty else { return image }
        let size = session.sourcePixelSize
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        var source = CIImage(cgImage: image)
        for mask in session.redactions {
            guard !mask.rect.isNull, !mask.rect.isInfinite,
                  mask.rect.minX.isFinite, mask.rect.maxX.isFinite,
                  mask.rect.minY.isFinite, mask.rect.maxY.isFinite else { return nil }
            let rect = mapped(mask.rect, sourceSize: size, destination: bounds).integral.intersection(bounds)
            guard !rect.isEmpty else { continue }
            let gray: CGFloat = mask.kind == .solid ? 0.08 : 0.25
            let cover = CIImage(color: CIColor(red: gray, green: gray, blue: gray))
            source = cover.cropped(to: rect).composited(over: source)
        }
        // Defer rasterization so a bounded preview of a tall Guide only requests the pixels it needs.
        return maskContext.createCGImage(source, from: bounds, format: .RGBA8,
                                         colorSpace: CGColorSpace(name: CGColorSpace.sRGB), deferred: true)
    }

    static func renderStepCard(
        step: GuideStep, image: CGImage, theme: GuideTheme, cardWidth: Int = 1440,
        advancedEdit: EditableScreenshotDocument? = nil, logo: CGImage? = nil, displayNumber: Int? = nil
    ) -> CGImage? {
        renderCard(step: step, image: image, theme: theme, cardWidth: cardWidth,
                   advancedEdit: advancedEdit, logo: logo, displayNumber: displayNumber)?.image
    }

    static func renderStepPreview(
        step: GuideStep, image: CGImage, theme: GuideTheme, cardWidth: Int = 1440,
        advancedEdit: EditableScreenshotDocument? = nil, logo: CGImage? = nil, displayNumber: Int? = nil
    ) -> GuideRenderedCard? {
        renderCard(step: step, image: image, theme: theme, cardWidth: cardWidth,
                   advancedEdit: advancedEdit, logo: logo, displayNumber: displayNumber,
                   maximumPixelDimension: 2048)
    }

    private static func renderCard(
        step: GuideStep,
        image: CGImage,
        theme: GuideTheme,
        cardWidth: Int = 1440,
        advancedEdit: EditableScreenshotDocument? = nil,
        logo: CGImage? = nil,
        displayNumber: Int? = nil,
        maximumPixelDimension: CGFloat? = nil
    ) -> GuideRenderedCard? {
        guard cardWidth > 144, let source = maskedSource(image, session: step.session) else { return nil }
        let renderedImage: CGImage
        let renderedImageSize: CGSize
        if let advancedEdit {
            let snapshot = advancedEdit.session.currentSnapshot
            guard let content = EditorRenderer.render(baseImage: source, snapshot: snapshot, maxPixelDimension: maximumPixelDimension),
                  let result = ScreenshotPresentationRenderer.renderWithLayout(
                    contentImage: content, presentation: snapshot.presentation,
                    maxPixelDimension: maximumPixelDimension, logicalContentSize: snapshot.cropRect.gscIntegralStandardized.size
                  ) else { return nil }
            renderedImage = result.image
            // Presentation results expose a raster-scaled layout. Guide marker
            // geometry must use the uncapped canvas, including Look/Mockup.
            renderedImageSize = ScreenshotPresentationRenderer.outputSize(
                for: snapshot.cropRect.gscIntegralStandardized.size,
                presentation: snapshot.presentation
            )
        } else {
            renderedImage = source
            renderedImageSize = CGSize(width: image.width, height: image.height)
        }
        let number = displayNumber ?? step.sequence
        let margin: CGFloat = 72
        let caption = step.caption.trimmingCharacters(in: .whitespacesAndNewlines)
        let showsStepNumber = step.showsStepNumber(using: theme)
        let showsActionTarget = step.showsActionTarget(using: theme)
        let numberedCaption = showsStepNumber ? "\(number). \(caption)" : caption
        let note = step.note.trimmingCharacters(in: .whitespacesAndNewlines)
        // The card is the shared visual representation for the editor preview
        // and every still-image export. Reserve enough space for both pieces of
        // step copy so notes do not silently disappear outside document exports.
        let captionHeight = textHeight(
            numberedCaption,
            font: CTFontCreateWithName("Helvetica-Bold" as CFString, 30, nil),
            width: CGFloat(cardWidth) - margin * 2
        )
        let noteHeight = note.isEmpty ? 0 : textHeight(
            "Note: \(note)",
            font: CTFontCreateWithName("Helvetica-Oblique" as CFString, 22, nil),
            width: CGFloat(cardWidth) - margin * 2
        )
        let legalCopy = theme.legalStatement?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let footerCopy = [theme.footer.trimmingCharacters(in: .whitespacesAndNewlines), legalCopy]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        let footerHeight = footerCopy.isEmpty ? 0 : textHeight(
            footerCopy,
            font: CTFontCreateWithName("Helvetica" as CFString, 17, nil),
            width: CGFloat(cardWidth) - margin * 2
        )
        let footerSpacing: CGFloat = footerCopy.isEmpty ? 0 : footerHeight + 16
        let headerHeight = max(150, captionHeight + (note.isEmpty ? 0 : noteHeight + 16) + footerSpacing + 44)
        let scale = min((CGFloat(cardWidth) - margin * 2) / renderedImageSize.width, 1)
        let imageSize = CGSize(width: renderedImageSize.width * scale, height: renderedImageSize.height * scale)
        let size = CGSize(width: CGFloat(cardWidth), height: imageSize.height + margin * 2 + headerHeight)
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        let rasterScale = maximumPixelDimension.map { min(1, $0 / max(size.width, size.height)) } ?? 1
        let rasterSize = CGSize(width: max(1, (size.width * rasterScale).rounded()), height: max(1, (size.height * rasterScale).rounded()))
        guard ScreenshotRasterBudget.contains(rasterSize), let context = CGContext(
            data: nil,
            width: Int(rasterSize.width),
            height: Int(rasterSize.height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        context.scaleBy(x: rasterSize.width / size.width, y: rasterSize.height / size.height)
        context.setFillColor(color(theme.backgroundColorHex, fallback: CGColor(gray: 0.96, alpha: 1)))
        context.fill(CGRect(origin: .zero, size: size))
        let imageRect = CGRect(x: margin, y: headerHeight + margin, width: imageSize.width, height: imageSize.height)
        if theme.showsScreenshotShadow {
            context.saveGState()
            context.setShadow(offset: CGSize(width: 0, height: -8), blur: 20, color: CGColor(gray: 0, alpha: 0.28))
            context.setFillColor(CGColor(gray: 0, alpha: 0.12))
            context.addPath(CGPath(roundedRect: imageRect, cornerWidth: theme.screenshotCornerRadius, cornerHeight: theme.screenshotCornerRadius, transform: nil))
            context.fillPath()
            context.restoreGState()
        }
        context.saveGState()
        let path = CGPath(roundedRect: imageRect, cornerWidth: theme.screenshotCornerRadius, cornerHeight: theme.screenshotCornerRadius, transform: nil)
        context.addPath(path)
        context.clip()
        context.draw(renderedImage, in: imageRect)
        context.restoreGState()

        if let marker = step.session.marker, !marker.isHidden {
            drawMarker(
                marker,
                number: number,
                showsNumber: showsStepNumber,
                showsActionTarget: showsActionTarget,
                in: imageRect,
                sourceSize: step.session.sourcePixelSize,
                theme: theme,
                context: context
            )
        }
        if step.session.showsCursor, let marker = step.session.marker {
            drawCursor(at: mapped(marker.target, sourceSize: step.session.sourcePixelSize, destination: imageRect), context: context)
        }
        if !footerCopy.isEmpty {
            drawSmallText(
                footerCopy,
                rect: CGRect(x: margin, y: 12, width: size.width - margin * 2, height: footerHeight),
                context: context
            )
        }
        let copyOriginY = margin * 0.45 + footerSpacing
        let noteRect = CGRect(x: margin, y: copyOriginY, width: size.width - margin * 2, height: noteHeight)
        let captionRect = CGRect(
            x: margin,
            y: note.isEmpty ? copyOriginY : noteRect.maxY + 16,
            width: size.width - margin * 2,
            height: captionHeight
        )
        drawCaption(caption, number: showsStepNumber ? number : nil, rect: captionRect, theme: theme, context: context)
        if !note.isEmpty {
            drawNote(note, rect: noteRect, theme: theme, context: context)
        }
        if !theme.organizationName.isEmpty {
            drawSmallText(theme.organizationName, rect: CGRect(x: margin, y: size.height - 36, width: size.width / 2, height: 24), context: context)
        }
        if let logo {
            let ratio = CGFloat(logo.width) / CGFloat(max(logo.height, 1))
            let logoHeight: CGFloat = 44
            context.draw(logo, in: CGRect(x: size.width - margin - logoHeight * ratio, y: size.height - 54, width: logoHeight * ratio, height: logoHeight))
        }
        guard let output = context.makeImage() else { return nil }
        return GuideRenderedCard(image: output, logicalSize: size,
                                 screenshotRect: CGRect(x: margin, y: margin, width: imageSize.width, height: imageSize.height))
    }

    static func renderPreview(
        project: GuideProject,
        images: [UUID: CGImage],
        advancedEdits: [UUID: EditableScreenshotDocument] = [:],
        logo: CGImage? = nil
    ) -> CGImage? {
        guard let step = project.steps.first(where: { !$0.isDeleted }),
              let image = images[step.id],
              let displayNumber = GuideStepNumbering.activeNumber(for: step.id, in: project.steps) else {
            return nil
        }
        return renderStepPreview(
            step: step,
            image: image,
            theme: project.theme,
            cardWidth: 960,
            advancedEdit: advancedEdits[step.id],
            logo: logo,
            displayNumber: displayNumber
        )?.image
    }

    private static func drawMarker(
        _ marker: GuideMarker,
        number: Int,
        showsNumber: Bool,
        showsActionTarget: Bool,
        in imageRect: CGRect,
        sourceSize: CGSize,
        theme: GuideTheme,
        context: CGContext
    ) {
        let target = mapped(marker.target, sourceSize: sourceSize, destination: imageRect)
        let tail = mapped(marker.tail, sourceSize: sourceSize, destination: imageRect)
        let markerColor = color(marker.colorHex ?? theme.markerColorHex, fallback: CGColor(red: 0.9, green: 0.1, blue: 0.08, alpha: 1))
        let targetRadius = showsActionTarget ? GuideMarkerGeometry.targetOuterRadius : 5
        context.setStrokeColor(markerColor)
        context.setFillColor(markerColor)
        context.setLineWidth(marker.lineWidth ?? theme.markerLineWidth)
        context.setLineCap(.round)
        if let connector = GuideMarkerGeometry.connector(
            from: tail,
            to: target,
            targetRadius: targetRadius
        ) {
            context.move(to: connector.start)
            context.addLine(to: connector.end)
            context.strokePath()
            drawMarkerHead(
                style: theme.markerHeadStyle,
                at: connector.end,
                angle: atan2(connector.end.y - connector.start.y, connector.end.x - connector.start.x),
                color: markerColor,
                context: context
            )
        }
        if showsActionTarget {
            drawTransparentTarget(at: target, color: markerColor, context: context)
        }
        guard showsNumber else { return }
        // Older themes can store "none" as the number style. An explicit
        // per-step opt-in should still produce a useful, visible number.
        let numberStyle = theme.markerNumberStyle == "none" ? "circle" : theme.markerNumberStyle
        let badgeRect = CGRect(x: tail.x - 18, y: tail.y - 18, width: 36, height: 36)
        switch numberStyle {
        case "plain": break
        case "square":
            context.addPath(CGPath(roundedRect: badgeRect, cornerWidth: 7, cornerHeight: 7, transform: nil))
            context.fillPath()
        default: context.fillEllipse(in: badgeRect)
        }
        let text = NSAttributedString(string: String(number), attributes: [
            .font: CTFontCreateWithName("Helvetica-Bold" as CFString, 20, nil),
            .foregroundColor: numberStyle == "plain" ? markerColor : CGColor(gray: 1, alpha: 1)
        ])
        let line = CTLineCreateWithAttributedString(text)
        let bounds = CTLineGetBoundsWithOptions(line, [])
        context.textPosition = CGPoint(x: tail.x - bounds.width / 2, y: tail.y - bounds.height / 2 - 2)
        CTLineDraw(line, context)
    }

    private static func drawMarkerHead(
        style: String,
        at point: CGPoint,
        angle: CGFloat,
        color: CGColor,
        context: CGContext
    ) {
        let head: CGFloat = 13
        context.setStrokeColor(color)
        context.setFillColor(color)
        if style == "circle" {
            context.setLineWidth(3)
            context.strokeEllipse(in: CGRect(x: point.x - 5, y: point.y - 5, width: 10, height: 10))
            return
        }

        context.move(to: point)
        context.addLine(to: CGPoint(
            x: point.x - head * cos(angle - .pi / 6),
            y: point.y - head * sin(angle - .pi / 6)
        ))
        context.addLine(to: CGPoint(
            x: point.x - head * cos(angle + .pi / 6),
            y: point.y - head * sin(angle + .pi / 6)
        ))
        if style == "open" {
            context.strokePath()
        } else {
            context.closePath()
            context.fillPath()
        }
    }

    private static func drawTransparentTarget(
        at target: CGPoint,
        color: CGColor,
        context: CGContext
    ) {
        let outerRadius = GuideMarkerGeometry.targetOuterRadius
        let innerRadius: CGFloat = 9
        context.saveGState()
        context.setFillColor(CGColor(gray: 0, alpha: 0))
        context.setStrokeColor(color.copy(alpha: 0.88) ?? color)
        context.setLineWidth(3)
        context.strokeEllipse(in: CGRect(
            x: target.x - outerRadius,
            y: target.y - outerRadius,
            width: outerRadius * 2,
            height: outerRadius * 2
        ))
        context.setStrokeColor(color.copy(alpha: 0.58) ?? color)
        context.setLineWidth(2)
        context.strokeEllipse(in: CGRect(
            x: target.x - innerRadius,
            y: target.y - innerRadius,
            width: innerRadius * 2,
            height: innerRadius * 2
        ))
        context.restoreGState()
    }

    private static func drawCaption(_ caption: String, number: Int?, rect: CGRect, theme: GuideTheme, context: CGContext) {
        let value = number.map { "\($0). \(caption)" } ?? caption
        let text = NSAttributedString(string: value, attributes: [
            .font: CTFontCreateWithName("Helvetica-Bold" as CFString, 30, nil),
            .foregroundColor: CGColor(gray: theme.appearance == .dark ? 0.96 : 0.08, alpha: 1)
        ])
        let framesetter = CTFramesetterCreateWithAttributedString(text)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(), CGPath(rect: rect, transform: nil), nil)
        CTFrameDraw(frame, context)
    }

    private static func drawNote(_ note: String, rect: CGRect, theme: GuideTheme, context: CGContext) {
        let text = NSAttributedString(string: "Note: \(note)", attributes: [
            .font: CTFontCreateWithName("Helvetica-Oblique" as CFString, 22, nil),
            .foregroundColor: CGColor(gray: theme.appearance == .dark ? 0.78 : 0.35, alpha: 1)
        ])
        let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(text), CFRange(), CGPath(rect: rect, transform: nil), nil)
        CTFrameDraw(frame, context)
    }

    private static func textHeight(_ value: String, font: CTFont, width: CGFloat) -> CGFloat {
        let text = NSAttributedString(string: value, attributes: [.font: font])
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            CTFramesetterCreateWithAttributedString(text),
            CFRange(),
            nil,
            CGSize(width: width, height: .greatestFiniteMagnitude),
            nil
        )
        return ceil(suggested.height)
    }

    private static func drawSmallText(_ value: String, rect: CGRect, context: CGContext) {
        let text = NSAttributedString(string: value, attributes: [
            .font: CTFontCreateWithName("Helvetica" as CFString, 17, nil),
            .foregroundColor: CGColor(gray: 0.35, alpha: 1)
        ])
        let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(text), CFRange(), CGPath(rect: rect, transform: nil), nil)
        CTFrameDraw(frame, context)
    }

    private static func drawCursor(at point: CGPoint, context: CGContext) {
        let path = CGMutablePath()
        path.move(to: point)
        path.addLine(to: CGPoint(x: point.x, y: point.y - 26))
        path.addLine(to: CGPoint(x: point.x + 7, y: point.y - 20))
        path.addLine(to: CGPoint(x: point.x + 13, y: point.y - 32))
        path.addLine(to: CGPoint(x: point.x + 18, y: point.y - 29))
        path.addLine(to: CGPoint(x: point.x + 12, y: point.y - 17))
        path.addLine(to: CGPoint(x: point.x + 21, y: point.y - 17))
        path.closeSubpath()
        context.saveGState()
        context.setShadow(offset: CGSize(width: 1, height: -2), blur: 3, color: CGColor(gray: 0, alpha: 0.55))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.setStrokeColor(CGColor(gray: 0, alpha: 0.95))
        context.setLineWidth(2)
        context.addPath(path)
        context.drawPath(using: .fillStroke)
        context.restoreGState()
    }

    private static func mapped(_ point: CGPoint, sourceSize: CGSize, destination: CGRect) -> CGPoint {
        guard sourceSize.width > 0, sourceSize.height > 0 else { return destination.origin }
        return CGPoint(x: destination.minX + point.x / sourceSize.width * destination.width, y: destination.minY + (1 - point.y / sourceSize.height) * destination.height)
    }

    private static func mapped(_ rect: CGRect, sourceSize: CGSize, destination: CGRect) -> CGRect {
        let first = mapped(rect.origin, sourceSize: sourceSize, destination: destination)
        let second = mapped(CGPoint(x: rect.maxX, y: rect.maxY), sourceSize: sourceSize, destination: destination)
        return CGRect(x: min(first.x, second.x), y: min(first.y, second.y), width: abs(second.x - first.x), height: abs(second.y - first.y))
    }

    private static func color(_ hex: String, fallback: CGColor) -> CGColor {
        let value = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard value.count == 6, let number = UInt64(value, radix: 16) else { return fallback }
        return CGColor(red: CGFloat((number >> 16) & 255) / 255, green: CGFloat((number >> 8) & 255) / 255, blue: CGFloat(number & 255) / 255, alpha: 1)
    }
}
