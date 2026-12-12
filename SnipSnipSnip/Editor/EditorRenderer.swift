import AppKit
import CoreText
import CoreImage

nonisolated private struct ArrowHeadGeometry {
    let tip: CGPoint
    let left: CGPoint
    let right: CGPoint

    var base: CGPoint {
        CGPoint(x: (left.x + right.x) / 2, y: (left.y + right.y) / 2)
    }

    var stealthNotch: CGPoint {
        CGPoint(
            x: base.x + (tip.x - base.x) * 0.38,
            y: base.y + (tip.y - base.y) * 0.38
        )
    }

    var diamondBack: CGPoint {
        CGPoint(
            x: base.x - (tip.x - base.x) * 0.55,
            y: base.y - (tip.y - base.y) * 0.55
        )
    }
}

nonisolated private struct RenderedAnnotation {
    let kind: AnnotationKind
    let style: AnnotationStyle
    let displayRect: CGRect
    let samplingLocalRect: CGRect
    let samplingDisplayRect: CGRect
    let measurementLabel: MeasurementLabelPlan?
}

private extension NSBezierPath {
    convenience init(cgPath: CGPath) {
        self.init()

        cgPath.applyWithBlock { elementPointer in
            let element = elementPointer.pointee
            let points = element.points

            switch element.type {
            case .moveToPoint:
                move(to: points[0])
            case .addLineToPoint:
                line(to: points[0])
            case .addQuadCurveToPoint:
                let currentPoint = currentPoint
                let controlPoint = points[0]
                let endPoint = points[1]
                curve(
                    to: endPoint,
                    controlPoint1: CGPoint(
                        x: currentPoint.x + (controlPoint.x - currentPoint.x) * 2 / 3,
                        y: currentPoint.y + (controlPoint.y - currentPoint.y) * 2 / 3
                    ),
                    controlPoint2: CGPoint(
                        x: endPoint.x + (controlPoint.x - endPoint.x) * 2 / 3,
                        y: endPoint.y + (controlPoint.y - endPoint.y) * 2 / 3
                    )
                )
            case .addCurveToPoint:
                curve(to: points[2], controlPoint1: points[0], controlPoint2: points[1])
            case .closeSubpath:
                close()
            @unknown default:
                break
            }
        }
    }
}

enum EditorRenderer {
    nonisolated private static let ciContext = CIContext(options: nil)
    nonisolated private static let croppedImageCache = RenderImageCache(totalCostLimit: 128 * 1024 * 1024)
    nonisolated private static let processedRedactionCache = RenderImageCache(totalCostLimit: 64 * 1024 * 1024)
    nonisolated private static let previewAttributedTextCache = RenderAttributedTextCache(totalCostLimit: 8 * 1024 * 1024)
    nonisolated(unsafe) private static var exportFontCache = [NSString: CTFont]()
    nonisolated(unsafe) private static var exportParagraphStyleCache = [NSString: NSParagraphStyle]()
    nonisolated private static let exportCacheLock = NSLock()

    nonisolated static func render(
        baseImage: CGImage,
        snapshot: EditorSnapshot,
        pinnedUIMapElements: [UIMapElement] = [],
        uiMapOverlayOptions: UIMapOverlayOptions = UIMapOverlayOptions(),
        maxPixelDimension: CGFloat? = nil
    ) -> CGImage? {
        let crop = snapshot.cropRect.gscIntegralStandardized
        guard crop.width.isFinite, crop.height.isFinite, crop.width > 0, crop.height > 0 else { return nil }
        let limit = maxPixelDimension.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let scale = limit.map { min(1, $0 / max(crop.width, crop.height)) } ?? 1
        let outputSize = CGSize(width: max(1, (crop.width * scale).rounded(.down)), height: max(1, (crop.height * scale).rounded(.down)))
        guard outputSize.width < CGFloat(Int.max), outputSize.height < CGFloat(Int.max) else { return nil }
        let width = Int(outputSize.width)
        let height = Int(outputSize.height)

        guard width > 0,
              height > 0,
              let croppedBase = croppedBaseImage(for: baseImage, crop: crop),
              let context = SRGBBitmapContext.make(
                  width: width,
                  height: height
              ) else {
            return nil
        }

        context.scaleBy(x: CGFloat(width) / crop.width, y: CGFloat(height) / crop.height)
        let projection = renderProjection(for: crop)
        let canvasRect = projection.destinationBounds

        context.interpolationQuality = .high
        context.draw(croppedBase, in: canvasRect)

        for annotation in snapshot.annotations {
            drawExport(
                annotation: annotation,
                croppedBase: croppedBase,
                projection: projection,
                context: context
            )
        }

        drawPinnedUIMapElementsExport(
            pinnedUIMapElements,
            options: uiMapOverlayOptions,
            projection: projection,
            context: context
        )

        return context.makeImage()
    }

    nonisolated static func displayBaseImage(baseImage: CGImage, snapshot: EditorSnapshot) -> CGImage? {
        let crop = snapshot.cropRect.gscIntegralStandardized

        guard crop.width > 0, crop.height > 0 else {
            return nil
        }

        return croppedBaseImage(for: baseImage, crop: crop)
    }

    static func draw(
        baseImage: CGImage,
        snapshot: EditorSnapshot,
        canvasRect: CGRect,
        draftAnnotations: [Annotation],
        pinnedUIMapElements: [UIMapElement] = [],
        uiMapOverlayOptions: UIMapOverlayOptions = UIMapOverlayOptions(),
        liveTextAnnotationID: UUID? = nil
    ) {
        drawContent(
            baseImage: baseImage,
            snapshot: snapshot,
            canvasRect: canvasRect,
            draftAnnotations: draftAnnotations,
            pinnedUIMapElements: pinnedUIMapElements,
            uiMapOverlayOptions: uiMapOverlayOptions,
            drawBaseImage: true,
            liveTextAnnotationID: liveTextAnnotationID
        )
    }

    enum AnnotationPreviewPass {
        case all
        case throughLiveText
        case aboveLiveText
    }

    static func drawAnnotations(
        baseImage: CGImage,
        snapshot: EditorSnapshot,
        canvasRect: CGRect,
        draftAnnotations: [Annotation],
        pinnedUIMapElements: [UIMapElement] = [],
        uiMapOverlayOptions: UIMapOverlayOptions = UIMapOverlayOptions(),
        liveTextAnnotationID: UUID? = nil,
        previewPass: AnnotationPreviewPass = .all
    ) {
        drawContent(
            baseImage: baseImage,
            snapshot: snapshot,
            canvasRect: canvasRect,
            draftAnnotations: draftAnnotations,
            pinnedUIMapElements: pinnedUIMapElements,
            uiMapOverlayOptions: uiMapOverlayOptions,
            drawBaseImage: false,
            liveTextAnnotationID: liveTextAnnotationID,
            previewPass: previewPass
        )
    }

    private static func drawContent(
        baseImage: CGImage,
        snapshot: EditorSnapshot,
        canvasRect: CGRect,
        draftAnnotations: [Annotation],
        pinnedUIMapElements: [UIMapElement],
        uiMapOverlayOptions: UIMapOverlayOptions,
        drawBaseImage: Bool,
        liveTextAnnotationID: UUID? = nil,
        previewPass: AnnotationPreviewPass = .all
    ) {
        guard let projection = previewProjection(for: baseImage, canvasRect: canvasRect) else {
            return
        }

        if drawBaseImage {
            NSImage(cgImage: baseImage, size: projection.sourceDocumentRect.size).draw(
                in: projection.destinationBounds,
                from: .zero,
                operation: .sourceOver,
                fraction: 1,
                respectFlipped: true,
                hints: nil
            )
        }

        let renderScale = displayScale(for: projection)

        let annotations = snapshot.annotations + draftAnnotations
        let liveTextIndex = annotations.firstIndex { $0.id == liveTextAnnotationID }
        if previewPass == .aboveLiveText, liveTextIndex == nil {
            return
        }
        let lastProcessedRedaction = annotations.lastIndex {
            $0.redactionMode == .blur || $0.redactionMode == .pixelate
        }
        // Filters must see the same lower layers as export. Build their source
        // incrementally only when a filter has preceding annotations; retain
        // native vector drawing for the visible preview itself.
        let sourceContext = lastProcessedRedaction.map { $0 > 0 } == true
            ? SRGBBitmapContext.make(width: baseImage.width, height: baseImage.height)
            : nil
        let sourceProjection = renderProjection(for: projection.sourceDocumentRect)
        sourceContext?.interpolationQuality = .high
        sourceContext?.draw(baseImage, in: sourceProjection.destinationBounds)
        for (index, annotation) in annotations.enumerated() {
            let samplesLowerLayers = annotation.redactionMode == .blur || annotation.redactionMode == .pixelate
            let source = samplesLowerLayers && index > 0 ? sourceContext?.makeImage() : baseImage
            let belongsToPass: Bool
            switch previewPass {
            case .all:
                belongsToPass = true
            case .throughLiveText:
                belongsToPass = liveTextIndex.map { index <= $0 } ?? true
            case .aboveLiveText:
                belongsToPass = liveTextIndex.map { index > $0 } ?? false
            }
            let drawsLiveTextBox = annotation.id == liveTextAnnotationID && annotation.editorTool == .text
            if belongsToPass && !drawsLiveTextBox {
                let displayed = annotation.id == liveTextAnnotationID && annotation.editorTool == .callout
                    ? annotation.updatingText("", refittingBounds: false)
                    : annotation
                draw(annotation: displayed, sourceImage: source, projection: projection, renderScale: renderScale)
            }
            if let sourceContext, let lastProcessedRedaction, index < lastProcessedRedaction {
                // Filters still sample the complete lower layer, including live text.
                drawExport(annotation: annotation, croppedBase: baseImage, projection: sourceProjection, context: sourceContext)
            }
        }

        if previewPass != .throughLiveText || liveTextIndex == nil {
            drawPinnedUIMapElementsPreview(
                pinnedUIMapElements,
                options: uiMapOverlayOptions,
                projection: projection,
                renderScale: renderScale
            )
        }
    }

    private static func draw(annotation: Annotation, sourceImage: CGImage?, projection: DocumentProjection, renderScale: CGFloat) {
        let rendered = renderedAnnotation(
            annotation,
            projection: projection,
            renderScale: renderScale,
            yAxisPointsDown: true,
            mapRect: { mapRect($0, using: projection) },
            mapPoint: { mapPoint($0, using: projection) }
        )

        if case let .redaction(shape) = rendered.kind {
            drawRedaction(shape.mode, geometry: rendered, sourceImage: sourceImage,
                rotationDegrees: annotation.rotationDegrees, scale: renderScale)
            return
        }

        if case let .spotlight(shape) = rendered.kind {
            drawSpotlight(
                shape,
                in: shape.rect,
                canvasRect: projection.destinationBounds,
                style: rendered.style,
                scale: renderScale,
                rotationDegrees: annotation.rotationDegrees,
                rotationCenter: rendered.displayRect.center
            )
            return
        }

        NSGraphicsContext.saveGraphicsState()
        rotatePreviewIfNeeded(degrees: annotation.rotationDegrees, around: rendered.displayRect.center)
        defer {
            NSGraphicsContext.restoreGraphicsState()
        }

        switch rendered.kind {
        case let .rectangle(shape):
            let path = rectanglePath(in: shape.rect, style: rendered.style)
            strokeAndFill(path: path, style: rendered.style)
        case let .ellipse(shape):
            let path = CGPath(ellipseIn: shape.rect, transform: nil)
            strokeAndFill(path: path, style: rendered.style)
        case let .line(shape):
            drawLine(
                from: shape.start,
                to: shape.end,
                style: rendered.style
            )
        case let .arrow(shape):
            drawArrow(
                shape,
                style: rendered.style,
                scale: renderScale
            )
        case let .statusMark(shape):
            drawStatusMark(in: shape.rect, style: rendered.style, scale: renderScale)
        case let .freehand(shape):
            drawFreehand(points: shape.points, style: rendered.style)
        case let .highlighter(shape):
            drawHighlighter(points: shape.points, style: rendered.style)
        case let .highlight(shape):
            drawHighlight(in: shape.rect, style: rendered.style, scale: renderScale)
        case let .text(shape):
            drawText(shape.text, alignment: shape.alignment, in: shape.rect, style: rendered.style, scale: renderScale)
        case let .callout(shape):
            drawCallout(
                shape,
                in: shape.rect,
                style: rendered.style,
                scale: renderScale
            )
        case let .measurement(shape):
            if let label = rendered.measurementLabel {
                drawMeasurement(label, from: shape.start, to: shape.end, style: rendered.style, scale: renderScale)
            }
        case .spotlight:
            assertionFailure("Spotlight annotations should return before generic rotation rendering")
        case let .imageOverlay(shape):
            drawImageOverlay(shape, in: shape.rect)
        case .redaction:
            assertionFailure("Redactions should return before generic rotation rendering")
        }
    }

    nonisolated private static func drawExport(annotation: Annotation, croppedBase: CGImage, projection: DocumentProjection, context: CGContext) {
        let renderScale: CGFloat = 1
        let rendered = renderedAnnotation(
            annotation,
            projection: projection,
            renderScale: renderScale,
            yAxisPointsDown: false,
            mapRect: { exportRect(for: $0, using: projection) },
            mapPoint: { exportPoint(for: $0, using: projection) }
        )

        if case let .redaction(shape) = rendered.kind {
            guard let sourceImage = shape.mode == .solid ? croppedBase : context.makeImage() else {
                drawFilteredRedaction(nil, rect: rendered.displayRect, rotationDegrees: -annotation.rotationDegrees, in: context) { _ in }
                return
            }
            let samplingTransform = TopLeftRectTransform(
                sourceBounds: CGRect(origin: .zero, size: projection.sourceDocumentRect.size),
                targetBounds: CGRect(x: 0, y: 0, width: sourceImage.width, height: sourceImage.height)
            )
            drawRedactionExport(shape.mode, geometry: rendered, sourceImage: sourceImage,
                sourceSamplingRect: samplingTransform.targetRect(fromSourceRect: rendered.samplingLocalRect),
                sourceSamplingScale: min(CGFloat(sourceImage.width) / projection.sourceDocumentRect.width,
                                         CGFloat(sourceImage.height) / projection.sourceDocumentRect.height),
                rotationDegrees: -annotation.rotationDegrees, scale: renderScale, context: context)
            return
        }

        if case let .spotlight(shape) = rendered.kind {
            drawSpotlightExport(
                shape,
                in: shape.rect,
                canvasRect: projection.destinationBounds,
                style: rendered.style,
                scale: renderScale,
                rotationDegrees: -annotation.rotationDegrees,
                rotationCenter: rendered.displayRect.center,
                context: context
            )
            return
        }

        context.saveGState()
        rotateExportIfNeeded(degrees: -annotation.rotationDegrees, around: rendered.displayRect.center, context: context)
        defer {
            context.restoreGState()
        }

        switch rendered.kind {
        case let .rectangle(shape):
            strokeAndFillExport(
                path: rectanglePath(in: shape.rect, style: rendered.style),
                style: rendered.style,
                context: context
            )
        case let .ellipse(shape):
            strokeAndFillExport(
                path: CGPath(ellipseIn: shape.rect, transform: nil),
                style: rendered.style,
                context: context
            )
        case let .line(shape):
            drawLineExport(
                from: shape.start,
                to: shape.end,
                style: rendered.style,
                context: context
            )
        case let .arrow(shape):
            drawArrowExport(
                shape,
                style: rendered.style,
                scale: renderScale,
                context: context
            )
        case let .statusMark(shape):
            drawStatusMarkExport(in: shape.rect, style: rendered.style, scale: renderScale, context: context)
        case let .freehand(shape):
            drawFreehandExport(
                points: shape.points,
                style: rendered.style,
                context: context
            )
        case let .highlighter(shape):
            drawHighlighterExport(
                points: shape.points,
                style: rendered.style,
                context: context
            )
        case let .highlight(shape):
            drawHighlightExport(
                in: shape.rect,
                style: rendered.style,
                scale: renderScale,
                context: context
            )
        case let .text(shape):
            drawTextExport(
                shape.text,
                alignment: shape.alignment,
                in: shape.rect,
                style: rendered.style,
                scale: renderScale,
                context: context
            )
        case let .callout(shape):
            drawCalloutExport(
                shape,
                in: shape.rect,
                style: rendered.style,
                scale: renderScale,
                context: context
            )
        case let .measurement(shape):
            if let label = rendered.measurementLabel {
                drawMeasurementExport(label, from: shape.start, to: shape.end,
                    style: rendered.style, scale: renderScale, context: context)
            }
        case .spotlight:
            assertionFailure("Spotlight annotations should return before generic rotation export rendering")
        case let .imageOverlay(shape):
            drawImageOverlayExport(
                shape,
                in: shape.rect,
                context: context
            )
        case .redaction:
            assertionFailure("Redactions should return before generic rotation export rendering")
        }
    }

    nonisolated private static func renderedAnnotation(
        _ annotation: Annotation,
        projection: DocumentProjection,
        renderScale: CGFloat,
        yAxisPointsDown: Bool,
        mapRect: (CGRect) -> CGRect,
        mapPoint: (CGPoint) -> CGPoint
    ) -> RenderedAnnotation {
        let style = annotation.style.scaledForDisplay(by: renderScale)
        let kind = annotation.kind.transformingGeometry(
            rect: mapRect,
            point: mapPoint
        )

        let scaledKind: AnnotationKind
        switch kind {
        case let .arrow(shape):
            scaledKind = .arrow(ArrowShape(
                start: shape.start,
                end: shape.end,
                curvature: shape.curvature * renderScale * (yAxisPointsDown ? 1 : -1),
                headStyle: shape.headStyle,
                label: shape.label,
                labelBoxColor: shape.labelBoxColor,
                labelPlacement: shape.labelPlacement,
                labelFontSize: shape.labelFontSize * renderScale,
                labelTextColor: shape.labelTextColor,
                headShape: shape.headShape,
                sequenceNumber: shape.sequenceNumber,
                badgeStyle: shape.badgeStyle
            ))
        default:
            scaledKind = kind
        }

        let unrotatedRect = annotation.kind.unrotatedBoundingRect(style: annotation.style)
        let samplingLocalRect = projection.sourceLocalRect(fromDocumentRect: annotation.boundingRect)
            .intersection(CGRect(origin: .zero, size: projection.sourceDocumentRect.size)).integral
        let samplingDocumentRect = samplingLocalRect.offsetBy(
            dx: projection.sourceDocumentRect.minX, dy: projection.sourceDocumentRect.minY)
        let measurementLabel: MeasurementLabelPlan?
        if case .measurement(let shape) = annotation.kind {
            measurementLabel = MeasurementAnnotationGeometry.label(for: shape, style: annotation.style)
                .projected(rect: mapRect, scale: renderScale)
        } else {
            measurementLabel = nil
        }
        return RenderedAnnotation(
            kind: scaledKind,
            style: style,
            displayRect: mapRect(unrotatedRect),
            samplingLocalRect: samplingLocalRect,
            samplingDisplayRect: mapRect(samplingDocumentRect),
            measurementLabel: measurementLabel
        )
    }

    private static func drawPinnedUIMapElementsPreview(
        _ elements: [UIMapElement],
        options: UIMapOverlayOptions,
        projection: DocumentProjection,
        renderScale: CGFloat
    ) {
        guard !elements.isEmpty else {
            return
        }

        for element in elements {
            let rect = mapRect(element.documentRect, using: projection).integral
            guard rect.width > 0, rect.height > 0 else {
                continue
            }

            let color = uiMapOverlayColor(for: element, options: options)
            if options.showsOutline {
                let path = NSBezierPath(
                    roundedRect: rect,
                    xRadius: scaled(4, by: renderScale),
                    yRadius: scaled(4, by: renderScale)
                )
                color.withAlphaComponent(0.18).setFill()
                path.fill()
                color.withAlphaComponent(0.95).setStroke()
                path.lineWidth = scaled(2, by: renderScale)
                path.stroke()
            }

            drawUIMapOverlayLabelPreview(
                for: element,
                rect: rect,
                canvasRect: projection.destinationBounds,
                color: color,
                options: options,
                renderScale: renderScale
            )
        }
    }

    nonisolated private static func drawPinnedUIMapElementsExport(
        _ elements: [UIMapElement],
        options: UIMapOverlayOptions,
        projection: DocumentProjection,
        context: CGContext
    ) {
        guard !elements.isEmpty else {
            return
        }

        for element in elements {
            let rect = exportRect(for: element.documentRect, using: projection).integral
            guard rect.width > 0, rect.height > 0 else {
                continue
            }

            let color = uiMapOverlayColor(for: element, options: options)
            if options.showsOutline {
                let path = CGPath(roundedRect: rect, cornerWidth: 4, cornerHeight: 4, transform: nil)
                context.saveGState()
                context.setFillColor(color.withAlphaComponent(0.18).cgColor)
                context.addPath(path)
                context.fillPath()
                context.setStrokeColor(color.withAlphaComponent(0.95).cgColor)
                context.setLineWidth(2)
                context.addPath(path)
                context.strokePath()
                context.restoreGState()
            }

            drawUIMapOverlayLabelExport(
                for: element,
                rect: rect,
                canvasRect: projection.destinationBounds,
                color: color,
                options: options,
                context: context
            )
        }
    }

    private static func drawUIMapOverlayLabelPreview(
        for element: UIMapElement,
        rect: CGRect,
        canvasRect: CGRect,
        color: NSColor,
        options: UIMapOverlayOptions,
        renderScale: CGFloat
    ) {
        let label = uiMapOverlayLabel(for: element, options: options)
        guard !label.isEmpty else {
            return
        }

        let fontSize = scaled(24, by: renderScale)
        let horizontalPadding = scaled(24, by: renderScale)
        let verticalPadding = scaled(12, by: renderScale)
        let textInsetX = scaled(12, by: renderScale)
        let textInsetY = scaled(6, by: renderScale)
        let cornerRadius = scaled(8, by: renderScale)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let attributedLabel = NSAttributedString(string: label, attributes: attributes)
        let labelSize = attributedLabel.size()
        let labelRect = uiMapOverlayLabelRect(
            for: rect,
            labelSize: labelSize,
            canvasRect: canvasRect,
            padding: CGSize(width: horizontalPadding, height: verticalPadding),
            gap: scaled(10, by: renderScale)
        )

        color.withAlphaComponent(0.92).setFill()
        NSBezierPath(roundedRect: labelRect, xRadius: cornerRadius, yRadius: cornerRadius).fill()
        attributedLabel.draw(at: CGPoint(x: labelRect.minX + textInsetX, y: labelRect.minY + textInsetY))
    }

    nonisolated private static func drawUIMapOverlayLabelExport(
        for element: UIMapElement,
        rect: CGRect,
        canvasRect: CGRect,
        color: NSColor,
        options: UIMapOverlayOptions,
        context: CGContext
    ) {
        let label = uiMapOverlayLabel(for: element, options: options)
        guard !label.isEmpty else {
            return
        }

        let font = exportFont(size: 12, bold: true)
        let labelSize = textSize(label, font: font)
        let labelRect = uiMapOverlayLabelRect(
            for: rect,
            labelSize: labelSize,
            canvasRect: canvasRect,
            padding: CGSize(width: 12, height: 6)
        )

        context.saveGState()
        context.setFillColor(color.withAlphaComponent(0.92).cgColor)
        context.addPath(CGPath(roundedRect: labelRect, cornerWidth: 6, cornerHeight: 6, transform: nil))
        context.fillPath()
        context.restoreGState()

        drawAttributedTextExport(
            label,
            in: labelRect.insetBy(dx: 6, dy: 3),
            font: font,
            color: NSColor.white.cgColor,
            alignment: .left,
            context: context
        )
    }

    nonisolated private static func uiMapOverlayColor(for element: UIMapElement, options: UIMapOverlayOptions) -> NSColor {
        if let outlineColor = options.outlineColor {
            return outlineColor.nsColor
        }

        return element.isRecognizedTextSupplement ? NSColor.systemOrange : NSColor.systemBlue
    }

    nonisolated private static func uiMapOverlayLabel(for element: UIMapElement, options: UIMapOverlayOptions) -> String {
        element.overlayLabelSegments(
            options: options,
            parentHierarchy: element.overlayParentHierarchy
        ).joined(separator: "  ")
    }

    nonisolated private static func uiMapOverlayLabelRect(
        for rect: CGRect,
        labelSize: CGSize,
        canvasRect: CGRect,
        padding: CGSize,
        gap: CGFloat = 8
    ) -> CGRect {
        let width = min(labelSize.width + padding.width, max(canvasRect.width, 1))
        let height = labelSize.height + padding.height
        let y = rect.minY - height - gap >= canvasRect.minY
            ? rect.minY - height - gap
            : min(rect.maxY + gap, canvasRect.maxY - height)
        let x = min(max(rect.minX, canvasRect.minX), canvasRect.maxX - width)

        return CGRect(
            x: x,
            y: max(canvasRect.minY, min(y, canvasRect.maxY - height)),
            width: max(width, 1),
            height: max(height, 1)
        ).integral
    }

    nonisolated private static func textSize(_ text: String, font: CTFont) -> CGSize {
        let attributed = NSAttributedString(
            string: text,
            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
        )
        let line = CTLineCreateWithAttributedString(attributed)
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        return CGSize(width: ceil(bounds.width), height: ceil(bounds.height))
    }

    private static func strokeAndFill(path: CGPath, style: AnnotationStyle) {
        let path = NSBezierPath(cgPath: path)

        if style.fillColor.alpha > 0 {
            style.fillColor.nsColor.setFill()
            path.fill()
        }

        if style.lineWidth > 0 {
            style.strokeColor.nsColor.setStroke()
            path.lineWidth = style.lineWidth
            applyStrokeStyle(style, to: path)
            path.stroke()
        }
    }

    nonisolated private static func strokeAndFillExport(path: CGPath, style: AnnotationStyle, context: CGContext) {
        context.saveGState()

        if style.fillColor.alpha > 0 {
            context.setFillColor(style.fillColor.cgColor)
            context.addPath(path)
            context.fillPath()
        }

        if style.lineWidth > 0 {
            context.setStrokeColor(style.strokeColor.cgColor)
            context.setLineWidth(style.lineWidth)
            applyStrokeStyle(style, to: context)
            context.addPath(path)
            context.strokePath()
        }

        context.restoreGState()
    }

    private static func drawLine(from start: CGPoint, to end: CGPoint, style: AnnotationStyle) {
        let path = linePath(from: start, to: end)
        stroke(path: path, style: style)
    }

    nonisolated private static func drawLineExport(from start: CGPoint, to end: CGPoint, style: AnnotationStyle, context: CGContext) {
        let path = linePath(from: start, to: end)
        strokeExport(path: path, style: style, context: context)
    }

    private static func stroke(path: CGPath, style: AnnotationStyle) {
        style.strokeColor.nsColor.setStroke()

        let path = NSBezierPath(cgPath: path)
        path.lineWidth = style.lineWidth
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        applyStrokeStyle(style, to: path)
        path.stroke()
    }

    nonisolated private static func strokeExport(path: CGPath, style: AnnotationStyle, context: CGContext) {
        context.saveGState()
        context.setStrokeColor(style.strokeColor.cgColor)
        context.setLineWidth(style.lineWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        applyStrokeStyle(style, to: context)
        context.addPath(path)
        context.strokePath()
        context.restoreGState()
    }

    nonisolated private static func linePath(from start: CGPoint, to end: CGPoint) -> CGPath {
        let path = CGMutablePath()
        path.move(to: start)
        path.addLine(to: end)
        return path
    }

    nonisolated static func arrowHeadLength(bodyLength: CGFloat, lineWidth: CGFloat, scale: CGFloat) -> CGFloat {
        guard bodyLength > 0 else {
            return max(lineWidth * 3.5, scaled(14, by: scale))
        }

        let baseLength = max(lineWidth * 3.5, scaled(14, by: scale))
        let proportionalLength = bodyLength * 0.14
        let strokeRelativeCap = max(lineWidth * 7, scaled(36, by: scale))
        let shortArrowCap = bodyLength * 0.38

        return min(min(max(baseLength, proportionalLength), strokeRelativeCap), shortArrowCap)
    }

    nonisolated static func arrowHeadPoints(
        tip: CGPoint,
        tail: CGPoint,
        curvature: CGFloat,
        lineWidth: CGFloat,
        scale: CGFloat
    ) -> (left: CGPoint, right: CGPoint) {
        let geometry = arrowHeadGeometry(
            tip: tip,
            tail: tail,
            curvature: curvature,
            lineWidth: lineWidth,
            scale: scale
        )

        return (geometry.left, geometry.right)
    }

    nonisolated private static func arrowHeadGeometry(
        tip: CGPoint,
        tail: CGPoint,
        curvature: CGFloat,
        lineWidth: CGFloat,
        scale: CGFloat
    ) -> ArrowHeadGeometry {
        let tangentAngle = EditorRenderGeometry.arrowEndpointTangentAngle(tip: tip, tail: tail, curvature: curvature)
        let bodyLength = hypot(tip.x - tail.x, tip.y - tail.y)
        let arrowLength = arrowHeadLength(bodyLength: bodyLength, lineWidth: lineWidth, scale: scale)
        let spread: CGFloat = .pi / 7

        return ArrowHeadGeometry(
            tip: tip,
            left: CGPoint(x: tip.x - cos(tangentAngle - spread) * arrowLength, y: tip.y - sin(tangentAngle - spread) * arrowLength),
            right: CGPoint(x: tip.x - cos(tangentAngle + spread) * arrowLength, y: tip.y - sin(tangentAngle + spread) * arrowLength)
        )
    }

    nonisolated private static func arrowBodyPath(for shape: ArrowShape) -> CGPath {
        EditorRenderGeometry.arrowBodyPath(for: shape)
    }

    nonisolated private static func arrowLabelGeometry(for shape: ArrowShape) -> (rect: CGRect, rotationDegrees: CGFloat) {
        EditorRenderGeometry.arrowLabelGeometry(for: shape, yAxisPointsDown: false)
    }

    nonisolated private static func arrowHeadPath(shape: ArrowHeadShape, tip: CGPoint, tail: CGPoint, curvature: CGFloat, lineWidth: CGFloat, scale: CGFloat) -> CGPath {
        let geometry = arrowHeadGeometry(tip: tip, tail: tail, curvature: curvature, lineWidth: lineWidth, scale: scale)
        let path = CGMutablePath()

        switch shape {
        case .open:
            path.move(to: tip)
            path.addLine(to: geometry.left)
            path.move(to: tip)
            path.addLine(to: geometry.right)
        case .triangle:
            path.move(to: tip)
            path.addLine(to: geometry.left)
            path.addLine(to: geometry.right)
            path.closeSubpath()
        case .stealth:
            path.move(to: tip)
            path.addLine(to: geometry.left)
            path.addLine(to: geometry.stealthNotch)
            path.addLine(to: geometry.right)
            path.closeSubpath()
        case .diamond:
            path.move(to: tip)
            path.addLine(to: geometry.left)
            path.addLine(to: geometry.diamondBack)
            path.addLine(to: geometry.right)
            path.closeSubpath()
        }

        return path
    }

    private static func drawArrowHeadPreview(shape: ArrowHeadShape, tip: CGPoint, tail: CGPoint, curvature: CGFloat, style: AnnotationStyle, scale: CGFloat) {
        let path = arrowHeadPath(shape: shape, tip: tip, tail: tail, curvature: curvature, lineWidth: style.lineWidth, scale: scale)
        style.strokeColor.nsColor.setStroke()
        style.strokeColor.nsColor.setFill()
        let bezierPath = NSBezierPath(cgPath: path)
        bezierPath.lineWidth = style.lineWidth
        bezierPath.lineCapStyle = .round
        bezierPath.lineJoinStyle = .round
        applyStrokeStyle(style, to: bezierPath)

        if shape == .open {
            bezierPath.stroke()
        } else {
            bezierPath.fill()
            bezierPath.stroke()
        }
    }

    nonisolated private static func drawArrowHeadExport(shape: ArrowHeadShape, tip: CGPoint, tail: CGPoint, curvature: CGFloat, style: AnnotationStyle, scale: CGFloat, context: CGContext) {
        let path = arrowHeadPath(shape: shape, tip: tip, tail: tail, curvature: curvature, lineWidth: style.lineWidth, scale: scale)
        context.saveGState()
        context.setStrokeColor(style.strokeColor.cgColor)
        context.setFillColor(style.strokeColor.cgColor)
        context.setLineWidth(style.lineWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        applyStrokeStyle(style, to: context)
        context.addPath(path)

        if shape == .open {
            context.strokePath()
        } else {
            context.drawPath(using: .fillStroke)
        }

        context.restoreGState()
    }

    private static func drawArrowLabel(_ shape: ArrowShape, style: AnnotationStyle, scale: CGFloat) {
        let labelGeometry = EditorRenderGeometry.arrowLabelGeometry(for: shape, yAxisPointsDown: true, scale: scale)
        NSGraphicsContext.saveGraphicsState()
        rotatePreviewIfNeeded(degrees: labelGeometry.rotationDegrees, around: labelGeometry.rect.center)
        defer { NSGraphicsContext.restoreGraphicsState() }

        if shape.labelBoxColor.alpha > 0 {
            let background = NSBezierPath(
                roundedRect: labelGeometry.rect,
                xRadius: scaled(8, by: scale),
                yRadius: scaled(8, by: scale)
            )
            shape.labelBoxColor.nsColor.setFill()
            background.fill()
        }

        drawCenteredText(
            shape.label,
            in: labelGeometry.rect,
            font: NSFont.systemFont(ofSize: max(shape.labelFontSize, scaled(8, by: scale)), weight: .semibold),
            color: shape.labelTextColor.resolvedColor(for: style.strokeColor)
        )
    }

    nonisolated private static func drawArrowLabelExport(_ shape: ArrowShape, style: AnnotationStyle, scale: CGFloat, context: CGContext) {
        let labelGeometry = arrowLabelGeometry(for: shape)
        context.saveGState()
        rotateExportIfNeeded(degrees: labelGeometry.rotationDegrees, around: labelGeometry.rect.center, context: context)

        if shape.labelBoxColor.alpha > 0 {
            context.setFillColor(shape.labelBoxColor.cgColor)
            context.addPath(CGPath(
                roundedRect: labelGeometry.rect,
                cornerWidth: scaled(8, by: scale),
                cornerHeight: scaled(8, by: scale),
                transform: nil
            ))
            context.fillPath()
        }

        drawCenteredTextExport(
            shape.label,
            in: labelGeometry.rect,
            font: exportFont(size: max(shape.labelFontSize, 8), bold: true),
            color: shape.labelTextColor.resolvedColor(for: style.strokeColor).cgColor,
            context: context
        )
        context.restoreGState()
    }

    private static func drawArrow(_ shape: ArrowShape, style: AnnotationStyle, scale: CGFloat) {
        stroke(path: arrowBodyPath(for: shape), style: style)
        drawArrowHeadPreview(shape: shape.headShape, tip: shape.end, tail: shape.start, curvature: shape.curvature, style: style, scale: scale)
        if shape.headStyle == .double {
            drawArrowHeadPreview(shape: shape.headShape, tip: shape.start, tail: shape.end, curvature: -shape.curvature, style: style, scale: scale)
        }

        if !shape.label.isEmpty {
            drawArrowLabel(shape, style: style, scale: scale)
        }
        if let number = shape.sequenceNumber {
            drawNumberedArrowBadge(number, shape: shape, style: style, scale: scale)
        }
    }

    nonisolated private static func drawArrowExport(_ shape: ArrowShape, style: AnnotationStyle, scale: CGFloat, context: CGContext) {
        strokeExport(path: arrowBodyPath(for: shape), style: style, context: context)
        drawArrowHeadExport(shape: shape.headShape, tip: shape.end, tail: shape.start, curvature: shape.curvature, style: style, scale: scale, context: context)
        if shape.headStyle == .double {
            drawArrowHeadExport(shape: shape.headShape, tip: shape.start, tail: shape.end, curvature: -shape.curvature, style: style, scale: scale, context: context)
        }

        if !shape.label.isEmpty {
            drawArrowLabelExport(shape, style: style, scale: scale, context: context)
        }
        if let number = shape.sequenceNumber {
            drawNumberedArrowBadgeExport(number, shape: shape, style: style, scale: scale, context: context)
        }
    }

    private static func drawNumberedArrowBadge(
        _ number: Int,
        shape: ArrowShape,
        style: AnnotationStyle,
        scale: CGFloat
    ) {
        let diameter = scaled(36, by: scale)
        let rect = CGRect(
            x: shape.start.x - diameter / 2,
            y: shape.start.y - diameter / 2,
            width: diameter,
            height: diameter
        )
        let path = NSBezierPath(ovalIn: rect)
        let fill = style.fillColor.alpha > 0 ? style.fillColor : style.strokeColor

        if shape.badgeStyle == .filled {
            fill.nsColor.setFill()
            path.fill()
        } else {
            fill.withAlpha(0.16).nsColor.setFill()
            path.fill()
        }
        style.strokeColor.nsColor.setStroke()
        path.lineWidth = max(style.lineWidth, scaled(2, by: scale))
        path.stroke()

        drawCenteredText(
            "\(number)",
            in: rect,
            font: NSFont.monospacedDigitSystemFont(
                ofSize: max(style.fontSize, scaled(14, by: scale)),
                weight: .bold
            ),
            color: shape.badgeStyle == .filled ? contrastingGlyphColor(for: fill) : style.strokeColor
        )
    }

    nonisolated private static func drawNumberedArrowBadgeExport(
        _ number: Int,
        shape: ArrowShape,
        style: AnnotationStyle,
        scale: CGFloat,
        context: CGContext
    ) {
        let diameter = scaled(36, by: scale)
        let rect = CGRect(
            x: shape.start.x - diameter / 2,
            y: shape.start.y - diameter / 2,
            width: diameter,
            height: diameter
        )
        let fill = style.fillColor.alpha > 0 ? style.fillColor : style.strokeColor

        context.saveGState()
        context.setFillColor((shape.badgeStyle == .filled ? fill : fill.withAlpha(0.16)).cgColor)
        context.addPath(CGPath(ellipseIn: rect, transform: nil))
        context.fillPath()
        context.setStrokeColor(style.strokeColor.cgColor)
        context.setLineWidth(max(style.lineWidth, scaled(2, by: scale)))
        context.addPath(CGPath(ellipseIn: rect, transform: nil))
        context.strokePath()
        context.restoreGState()

        drawCenteredTextExport(
            "\(number)",
            in: rect,
            font: exportFont(size: max(style.fontSize, scaled(14, by: scale)), bold: true),
            color: (shape.badgeStyle == .filled ? contrastingGlyphColor(for: fill) : style.strokeColor).cgColor,
            context: context
        )
    }

    nonisolated private static func contrastingGlyphColor(for color: RGBAColor) -> RGBAColor {
        let luminance = 0.2126 * color.red + 0.7152 * color.green + 0.0722 * color.blue
        return luminance > 0.58 ? .redactionFill : .textForeground
    }

    private static func drawStatusMark(in rect: CGRect, style: AnnotationStyle, scale: CGFloat) {
        let badgeRect = rect.insetBy(dx: style.lineWidth / 2, dy: style.lineWidth / 2)
        let badge = NSBezierPath(ovalIn: badgeRect)
        var markRect = badgeRect
        let glyphColor: RGBAColor

        switch style.statusMarkVisualStyle {
        case .outlined:
            if style.fillColor.alpha > 0 {
                style.fillColor.nsColor.setFill()
                badge.fill()
            }
            style.strokeColor.nsColor.setStroke()
            badge.lineWidth = style.lineWidth
            badge.stroke()
            glyphColor = style.strokeColor
        case .filled:
            let cartoonRect = badgeRect.insetBy(dx: badgeRect.width * 0.04, dy: badgeRect.height * 0.04)
            let cartoonBadge = NSBezierPath(cgPath: cartoonBadgePath(in: cartoonRect))
            style.strokeColor.nsColor.setFill()
            cartoonBadge.fill()
            markRect = cartoonRect.insetBy(dx: cartoonRect.width * 0.08, dy: cartoonRect.height * 0.08)
            glyphColor = style.fillColor.alpha > 0 ? style.fillColor : .textForeground
        case .sticker:
            (style.fillColor.alpha > 0 ? style.fillColor : style.strokeColor.withAlpha(0.12)).nsColor.setFill()
            let vintageBadge = NSBezierPath(cgPath: vintageBadgePath(in: badgeRect))
            vintageBadge.fill()
            style.strokeColor.nsColor.setStroke()
            vintageBadge.lineWidth = max(style.lineWidth * 0.75, scaled(2, by: scale))
            vintageBadge.lineJoinStyle = .round
            vintageBadge.stroke()
            markRect = badgeRect.insetBy(dx: badgeRect.width * 0.18, dy: badgeRect.height * 0.16)
            glyphColor = style.strokeColor
        }

        let mark = statusMarkPath(in: markRect, symbol: style.statusMarkSymbol)
        glyphColor.nsColor.setStroke()
        let glyph = NSBezierPath(cgPath: mark)
        glyph.lineWidth = max(style.lineWidth, scaled(3, by: scale))
        glyph.lineCapStyle = .round
        glyph.lineJoinStyle = .round
        glyph.stroke()
    }

    nonisolated private static func drawStatusMarkExport(in rect: CGRect, style: AnnotationStyle, scale: CGFloat, context: CGContext) {
        let badgeRect = rect.insetBy(dx: style.lineWidth / 2, dy: style.lineWidth / 2)
        let badge = CGPath(ellipseIn: badgeRect, transform: nil)
        var markRect = badgeRect
        let glyphColor: RGBAColor

        context.saveGState()
        switch style.statusMarkVisualStyle {
        case .outlined:
            if style.fillColor.alpha > 0 {
                context.setFillColor(style.fillColor.cgColor)
                context.addPath(badge)
                context.fillPath()
            }
            context.setStrokeColor(style.strokeColor.cgColor)
            context.setLineWidth(style.lineWidth)
            context.addPath(badge)
            context.strokePath()
            glyphColor = style.strokeColor
        case .filled:
            let cartoonRect = badgeRect.insetBy(dx: badgeRect.width * 0.04, dy: badgeRect.height * 0.04)
            context.setFillColor(style.strokeColor.cgColor)
            context.addPath(cartoonBadgePath(in: cartoonRect))
            context.fillPath()
            markRect = cartoonRect.insetBy(dx: cartoonRect.width * 0.08, dy: cartoonRect.height * 0.08)
            glyphColor = style.fillColor.alpha > 0 ? style.fillColor : .textForeground
        case .sticker:
            context.setFillColor((style.fillColor.alpha > 0 ? style.fillColor : style.strokeColor.withAlpha(0.12)).cgColor)
            context.addPath(vintageBadgePath(in: badgeRect))
            context.fillPath()
            context.setStrokeColor(style.strokeColor.cgColor)
            context.setLineWidth(max(style.lineWidth * 0.75, scaled(2, by: scale)))
            context.setLineJoin(.round)
            context.addPath(vintageBadgePath(in: badgeRect))
            context.strokePath()
            markRect = badgeRect.insetBy(dx: badgeRect.width * 0.18, dy: badgeRect.height * 0.16)
            glyphColor = style.strokeColor
        }

        let mark = statusMarkPath(in: markRect, symbol: style.statusMarkSymbol)
        context.setStrokeColor(glyphColor.cgColor)
        context.setLineWidth(max(style.lineWidth, scaled(3, by: scale)))
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.addPath(mark)
        context.strokePath()
        context.restoreGState()
    }

    nonisolated private static func cartoonBadgePath(in rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        let center = rect.center
        let outerRadius = min(rect.width, rect.height) / 2
        let innerRadius = outerRadius * 0.82

        for index in 0..<16 {
            let angle = -CGFloat.pi / 2 + CGFloat(index) * .pi / 8
            let radius = index.isMultiple(of: 2) ? outerRadius : innerRadius
            let point = CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius)
            if index == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        path.closeSubpath()
        return path
    }

    nonisolated private static func vintageBadgePath(in rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX + rect.width * 0.16, y: rect.minY + rect.height * 0.08))
        path.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.16, y: rect.minY + rect.height * 0.08))
        path.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.06, y: rect.minY + rect.height * 0.20))
        path.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.18, y: rect.minY + rect.height * 0.70))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY - rect.height * 0.06))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.18, y: rect.minY + rect.height * 0.70))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.06, y: rect.minY + rect.height * 0.20))
        path.closeSubpath()
        return path
    }

    nonisolated private static func statusMarkPath(in rect: CGRect, symbol: StatusMarkSymbol) -> CGPath {
        let path = CGMutablePath()
        switch symbol {
        case .checkmark:
            path.move(to: CGPoint(x: rect.minX + rect.width * 0.22, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.43, y: rect.maxY - rect.height * 0.24))
            path.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.20, y: rect.minY + rect.height * 0.24))
        case .xmark:
            path.move(to: CGPoint(x: rect.minX + rect.width * 0.26, y: rect.minY + rect.height * 0.26))
            path.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.26, y: rect.maxY - rect.height * 0.26))
            path.move(to: CGPoint(x: rect.maxX - rect.width * 0.26, y: rect.minY + rect.height * 0.26))
            path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.26, y: rect.maxY - rect.height * 0.26))
        }
        return path
    }

    private static func drawFreehand(points: [CGPoint], style: AnnotationStyle) {
        let path = freehandPath(points: points, style: style)
        guard !path.isEmpty else {
            return
        }

        stroke(path: path, style: style)
    }

    nonisolated private static func drawFreehandExport(points: [CGPoint], style: AnnotationStyle, context: CGContext) {
        let path = freehandPath(points: points, style: style)
        guard !path.isEmpty else {
            return
        }

        strokeExport(path: path, style: style, context: context)
    }

    private static func drawHighlighter(points: [CGPoint], style: AnnotationStyle) {
        let path = freehandPath(points: points, style: style)
        guard !path.isEmpty else {
            return
        }

        NSGraphicsContext.current?.cgContext.saveGState()
        NSGraphicsContext.current?.cgContext.setBlendMode(.multiply)
        stroke(path: path, style: style)
        NSGraphicsContext.current?.cgContext.restoreGState()
    }

    nonisolated private static func drawHighlighterExport(points: [CGPoint], style: AnnotationStyle, context: CGContext) {
        let path = freehandPath(points: points, style: style)
        guard !path.isEmpty else {
            return
        }

        context.saveGState()
        context.setBlendMode(.multiply)
        strokeExport(path: path, style: style, context: context)
        context.restoreGState()
    }

    nonisolated private static func rectanglePath(in rect: CGRect, style: AnnotationStyle) -> CGPath {
        let radius = min(style.cornerRadius, min(rect.width, rect.height) / 2)
        guard radius > 0 else {
            return CGPath(rect: rect, transform: nil)
        }

        return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    nonisolated private static func roundedRectPath(in rect: CGRect, radius: CGFloat) -> CGPath {
        CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    private static func applyStrokeStyle(_ style: AnnotationStyle, to path: NSBezierPath) {
        let pattern = style.dashStyle.pattern.map { $0 * max(style.lineWidth / 4, 1) }
        guard !pattern.isEmpty else {
            path.setLineDash(nil, count: 0, phase: 0)
            return
        }

        var mutablePattern = pattern
        path.setLineDash(&mutablePattern, count: mutablePattern.count, phase: 0)
    }

    nonisolated private static func applyStrokeStyle(_ style: AnnotationStyle, to context: CGContext) {
        let pattern = style.dashStyle.pattern.map { $0 * max(style.lineWidth / 4, 1) }
        context.setLineDash(phase: 0, lengths: pattern)
    }

    nonisolated private static func simplifiedFreehandPoints(_ points: [CGPoint], tolerance: CGFloat) -> [CGPoint] {
        guard points.count > 2, tolerance > 0 else {
            return points
        }

        var simplified: [CGPoint] = [points[0]]
        for point in points.dropFirst().dropLast() {
            if hypot(point.x - simplified.last!.x, point.y - simplified.last!.y) >= tolerance {
                simplified.append(point)
            }
        }
        simplified.append(points[points.count - 1])
        return simplified
    }

    nonisolated private static func freehandPath(points: [CGPoint], style: AnnotationStyle) -> CGPath {
        let simplified = simplifiedFreehandPoints(points, tolerance: style.freehandSimplification)
        return smoothedFreehandPath(simplified, smoothing: style.freehandSmoothing)
    }

    nonisolated private static func smoothedFreehandPath(_ points: [CGPoint], smoothing: CGFloat) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else {
            return path
        }

        path.move(to: first)
        let clampedSmoothing = max(0, min(smoothing, 1))
        guard points.count > 2, clampedSmoothing > 0.01 else {
            for point in points.dropFirst() {
                path.addLine(to: point)
            }
            return path
        }

        for index in 1..<(points.count - 1) {
            let targetMidpoint = CGPoint(
                x: (points[index].x + points[index + 1].x) / 2,
                y: (points[index].y + points[index + 1].y) / 2
            )
            let currentPoint = points[index]
            let midpoint = CGPoint(
                x: currentPoint.x + (targetMidpoint.x - currentPoint.x) * clampedSmoothing,
                y: currentPoint.y + (targetMidpoint.y - currentPoint.y) * clampedSmoothing
            )
            path.addCurve(to: midpoint, control1: currentPoint, control2: currentPoint)
        }
        if let last = points.last {
            path.addLine(to: last)
        }
        return path
    }

    private static func drawHighlight(in rect: CGRect, style: AnnotationStyle, scale: CGFloat) {
        let radius = scaled(10, by: scale)
        let path = roundedRectPath(in: rect, radius: radius)
        strokeAndFill(path: path, style: style)
    }

    nonisolated private static func drawHighlightExport(in rect: CGRect, style: AnnotationStyle, scale: CGFloat, context: CGContext) {
        let radius = scaled(10, by: scale)
        strokeAndFillExport(
            path: roundedRectPath(in: rect, radius: radius),
            style: style,
            context: context
        )
    }

    private static func drawText(_ text: String, alignment: TextAlignmentMode, in rect: CGRect, style: AnnotationStyle, scale: CGFloat) {
        let alignedRect = rect.integral
        let cornerRadius = scaled(12, by: scale)
        let background = NSBezierPath(roundedRect: alignedRect, xRadius: cornerRadius, yRadius: cornerRadius)
        style.fillColor.nsColor.setFill()
        background.fill()

        let attributedText = previewAttributedText(
            text,
            font: NSFont.systemFont(ofSize: style.fontSize, weight: .semibold),
            color: style.strokeColor,
            alignment: alignment.nsTextAlignment,
            lineBreakMode: .byWordWrapping
        )

        attributedText.draw(in: alignedRect.insetBy(dx: scaled(12, by: scale), dy: scaled(10, by: scale)))
    }

    nonisolated private static func drawTextExport(_ text: String, alignment: TextAlignmentMode, in rect: CGRect, style: AnnotationStyle, scale: CGFloat, context: CGContext) {
        let cornerRadius = scaled(12, by: scale)
        let backgroundPath = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

        context.saveGState()
        context.setFillColor(style.fillColor.cgColor)
        context.addPath(backgroundPath)
        context.fillPath()
        context.restoreGState()

        drawAttributedTextExport(
            text,
            in: rect.insetBy(dx: scaled(12, by: scale), dy: scaled(10, by: scale)),
            font: exportFont(size: style.fontSize),
            color: style.strokeColor.cgColor,
            alignment: alignment.nsTextAlignment,
            context: context
        )
    }

    private static func drawCallout(_ shape: CalloutShape, in rect: CGRect, style: AnnotationStyle, scale: CGFloat) {
        let alignedRect = rect.integral
        let badgeDiameter = min(max(alignedRect.height - scaled(18, by: scale), scaled(32, by: scale)), scaled(48, by: scale))
        let badgeRect = CGRect(
            x: alignedRect.minX + scaled(10, by: scale),
            y: alignedRect.midY - badgeDiameter / 2,
            width: badgeDiameter,
            height: badgeDiameter
        )
        let bodyRect = CGRect(
            x: badgeRect.maxX - scaled(8, by: scale),
            y: alignedRect.minY,
            width: alignedRect.width - badgeDiameter + scaled(8, by: scale),
            height: alignedRect.height
        )

        let bodyCornerRadius = scaled(16, by: scale)
        let bodyPath = NSBezierPath(roundedRect: bodyRect, xRadius: bodyCornerRadius, yRadius: bodyCornerRadius)
        if let leaderPoint = shape.leaderPoint {
            drawLine(from: leaderPoint, to: CGPoint(x: badgeRect.minX, y: badgeRect.midY), style: style)
        }

        if shape.style == .filled {
            style.fillColor.nsColor.setFill()
            bodyPath.fill()
        } else {
            let borderFill = style.fillColor.withAlpha(0.18)
            borderFill.nsColor.setFill()
            bodyPath.fill()
            style.strokeColor.nsColor.setStroke()
            bodyPath.lineWidth = max(style.lineWidth, 2)
            bodyPath.stroke()
        }

        let badgePath = NSBezierPath(ovalIn: badgeRect)
        if shape.style == .filled {
            style.fillColor.nsColor.setFill()
            badgePath.fill()
        } else {
            style.strokeColor.nsColor.setStroke()
            style.fillColor.withAlpha(0.12).nsColor.setFill()
            badgePath.lineWidth = max(style.lineWidth, 2)
            badgePath.fill()
            badgePath.stroke()
        }

        let numberText = previewAttributedText(
            "\(shape.number)",
            font: NSFont.monospacedDigitSystemFont(ofSize: max(style.fontSize - scaled(2, by: scale), scaled(16, by: scale)), weight: .bold),
            color: style.strokeColor
        )
        let numberSize = numberText.size()
        numberText.draw(
            at: CGPoint(x: badgeRect.midX - numberSize.width / 2, y: badgeRect.midY - numberSize.height / 2),
            )

        let bodyText = previewAttributedText(
            shape.text,
            font: NSFont.systemFont(ofSize: style.fontSize, weight: .semibold),
            color: style.strokeColor,
            alignment: shape.alignment.nsTextAlignment,
            lineBreakMode: .byWordWrapping
        )
        bodyText.draw(in: bodyRect.insetBy(dx: scaled(20, by: scale), dy: scaled(12, by: scale)))
    }

    nonisolated private static func drawCalloutExport(_ shape: CalloutShape, in rect: CGRect, style: AnnotationStyle, scale: CGFloat, context: CGContext) {
        let badgeDiameter = min(max(rect.height - scaled(18, by: scale), scaled(32, by: scale)), scaled(48, by: scale))
        let badgeRect = CGRect(
            x: rect.minX + scaled(10, by: scale),
            y: rect.midY - badgeDiameter / 2,
            width: badgeDiameter,
            height: badgeDiameter
        )
        let bodyRect = CGRect(
            x: badgeRect.maxX - scaled(8, by: scale),
            y: rect.minY,
            width: rect.width - badgeDiameter + scaled(8, by: scale),
            height: rect.height
        )

        if let leaderPoint = shape.leaderPoint {
            drawLineExport(from: leaderPoint, to: CGPoint(x: badgeRect.minX, y: badgeRect.midY), style: style, context: context)
        }

        context.saveGState()
        if shape.style == .filled {
            context.setFillColor(style.fillColor.cgColor)
            context.addPath(CGPath(roundedRect: bodyRect, cornerWidth: scaled(16, by: scale), cornerHeight: scaled(16, by: scale), transform: nil))
            context.fillPath()
            context.addPath(CGPath(ellipseIn: badgeRect, transform: nil))
            context.fillPath()
        } else {
            context.setFillColor(style.fillColor.withAlpha(0.18).cgColor)
            context.addPath(CGPath(roundedRect: bodyRect, cornerWidth: scaled(16, by: scale), cornerHeight: scaled(16, by: scale), transform: nil))
            context.fillPath()
            context.addPath(CGPath(ellipseIn: badgeRect, transform: nil))
            context.fillPath()
            context.setStrokeColor(style.strokeColor.cgColor)
            context.setLineWidth(max(style.lineWidth, 2))
            context.addPath(CGPath(roundedRect: bodyRect, cornerWidth: scaled(16, by: scale), cornerHeight: scaled(16, by: scale), transform: nil))
            context.strokePath()
            context.addPath(CGPath(ellipseIn: badgeRect, transform: nil))
            context.strokePath()
        }
        context.restoreGState()

        drawCenteredTextExport(
            "\(shape.number)",
            in: badgeRect,
            font: exportFont(size: max(style.fontSize - scaled(2, by: scale), scaled(16, by: scale)), bold: true),
            color: style.strokeColor.cgColor,
            context: context
        )

        drawAttributedTextExport(
            shape.text,
            in: bodyRect.insetBy(dx: scaled(20, by: scale), dy: scaled(12, by: scale)),
            font: exportFont(size: style.fontSize),
            color: style.strokeColor.cgColor,
            alignment: shape.alignment.nsTextAlignment,
            context: context
        )
    }

    private static func drawMeasurement(_ label: MeasurementLabelPlan, from start: CGPoint, to end: CGPoint, style: AnnotationStyle, scale: CGFloat) {
        drawLine(from: start, to: end, style: style)

        let tickLength = scaled(8, by: scale)
        drawMeasurementTick(at: start, toward: end, length: tickLength, style: style)
        drawMeasurementTick(at: end, toward: start, length: tickLength, style: style)

        let labelRect = label.rect
        let background = NSBezierPath(roundedRect: labelRect, xRadius: scaled(8, by: scale), yRadius: scaled(8, by: scale))
        style.fillColor.nsColor.setFill()
        background.fill()
        drawCenteredText(label.text, in: labelRect, font: label.font, color: style.strokeColor)
    }

    nonisolated private static func drawMeasurementExport(_ label: MeasurementLabelPlan, from start: CGPoint, to end: CGPoint, style: AnnotationStyle, scale: CGFloat, context: CGContext) {
        drawLineExport(from: start, to: end, style: style, context: context)

        let tickLength = scaled(8, by: scale)
        drawMeasurementTickExport(at: start, toward: end, length: tickLength, style: style, context: context)
        drawMeasurementTickExport(at: end, toward: start, length: tickLength, style: style, context: context)

        let labelRect = label.rect
        context.saveGState()
        context.setFillColor(style.fillColor.cgColor)
        context.addPath(CGPath(roundedRect: labelRect, cornerWidth: 8, cornerHeight: 8, transform: nil))
        context.fillPath()
        context.restoreGState()
        drawCenteredTextExport(label.text, in: labelRect, font: label.font as CTFont, color: style.strokeColor.cgColor, context: context)
    }

    private static func drawMeasurementTick(at point: CGPoint, toward other: CGPoint, length: CGFloat, style: AnnotationStyle) {
        let angle = atan2(other.y - point.y, other.x - point.x) + .pi / 2
        let delta = CGPoint(x: cos(angle) * length / 2, y: sin(angle) * length / 2)
        drawLine(
            from: CGPoint(x: point.x - delta.x, y: point.y - delta.y),
            to: CGPoint(x: point.x + delta.x, y: point.y + delta.y),
            style: style
        )
    }

    nonisolated private static func drawMeasurementTickExport(at point: CGPoint, toward other: CGPoint, length: CGFloat, style: AnnotationStyle, context: CGContext) {
        let angle = atan2(other.y - point.y, other.x - point.x) + .pi / 2
        let delta = CGPoint(x: cos(angle) * length / 2, y: sin(angle) * length / 2)
        drawLineExport(
            from: CGPoint(x: point.x - delta.x, y: point.y - delta.y),
            to: CGPoint(x: point.x + delta.x, y: point.y + delta.y),
            style: style,
            context: context
        )
    }

    private static func drawSpotlight(
        _ shape: SpotlightShape,
        in rect: CGRect,
        canvasRect: CGRect,
        style: AnnotationStyle,
        scale: CGFloat,
        rotationDegrees: CGFloat,
        rotationCenter: CGPoint
    ) {
        let path = NSBezierPath(rect: canvasRect)
        path.append(
            spotlightPreviewPath(
                for: shape,
                rect: rect,
                scale: scale,
                rotationDegrees: rotationDegrees,
                rotationCenter: rotationCenter
            )
        )
        path.windingRule = .evenOdd
        style.fillColor.nsColor.withAlphaComponent(max(min(style.effectRadius / 100, 0.9), 0.05)).setFill()
        path.fill()

        let outline = spotlightPreviewPath(
            for: shape,
            rect: rect,
            scale: scale,
            rotationDegrees: rotationDegrees,
            rotationCenter: rotationCenter
        )
        outline.lineWidth = max(style.lineWidth, 1)
        style.strokeColor.nsColor.setStroke()
        outline.stroke()
    }

    nonisolated private static func drawSpotlightExport(
        _ shape: SpotlightShape,
        in rect: CGRect,
        canvasRect: CGRect,
        style: AnnotationStyle,
        scale: CGFloat,
        rotationDegrees: CGFloat,
        rotationCenter: CGPoint,
        context: CGContext
    ) {
        context.saveGState()
        context.setFillColor(style.fillColor.withAlpha(max(min(style.effectRadius / 100, 0.9), 0.05)).cgColor)
        context.addRect(canvasRect)
        context.addPath(
            spotlightExportPath(
                for: shape,
                rect: rect,
                scale: scale,
                rotationDegrees: rotationDegrees,
                rotationCenter: rotationCenter
            )
        )
        context.drawPath(using: .eoFill)

        context.setStrokeColor(style.strokeColor.cgColor)
        context.setLineWidth(max(style.lineWidth, 1))
        context.addPath(
            spotlightExportPath(
                for: shape,
                rect: rect,
                scale: scale,
                rotationDegrees: rotationDegrees,
                rotationCenter: rotationCenter
            )
        )
        context.strokePath()
        context.restoreGState()
    }

    private static func spotlightPreviewPath(
        for shape: SpotlightShape,
        rect: CGRect,
        scale: CGFloat,
        rotationDegrees: CGFloat,
        rotationCenter: CGPoint
    ) -> NSBezierPath {
        let path = shape.isEllipse
            ? NSBezierPath(ovalIn: rect)
            : NSBezierPath(roundedRect: rect, xRadius: scaled(10, by: scale), yRadius: scaled(10, by: scale))
        guard rotationDegrees != 0 else {
            return path
        }

        let transform = NSAffineTransform()
        transform.translateX(by: rotationCenter.x, yBy: rotationCenter.y)
        transform.rotate(byDegrees: rotationDegrees)
        transform.translateX(by: -rotationCenter.x, yBy: -rotationCenter.y)
        path.transform(using: transform as AffineTransform)
        return path
    }

    nonisolated private static func spotlightExportPath(
        for shape: SpotlightShape,
        rect: CGRect,
        scale: CGFloat,
        rotationDegrees: CGFloat,
        rotationCenter: CGPoint
    ) -> CGPath {
        let basePath = shape.isEllipse
            ? CGPath(ellipseIn: rect, transform: nil)
            : CGPath(
                roundedRect: rect,
                cornerWidth: scaled(10, by: scale),
                cornerHeight: scaled(10, by: scale),
                transform: nil
            )
        guard rotationDegrees != 0 else {
            return basePath
        }

        var transform = CGAffineTransform.identity
        transform = transform.translatedBy(x: rotationCenter.x, y: rotationCenter.y)
        transform = transform.rotated(by: rotationDegrees * .pi / 180)
        transform = transform.translatedBy(x: -rotationCenter.x, y: -rotationCenter.y)
        return basePath.copy(using: &transform) ?? basePath
    }

    private static func drawImageOverlay(_ shape: ImageOverlayShape, in rect: CGRect) {
        NSImage(cgImage: shape.image, size: rect.size).draw(
            in: rect,
            from: .zero,
            operation: .sourceOver,
            fraction: shape.opacity,
            respectFlipped: true,
            hints: nil
        )
    }

    nonisolated private static func drawImageOverlayExport(_ shape: ImageOverlayShape, in rect: CGRect, context: CGContext) {
        context.saveGState()
        context.setAlpha(shape.opacity)
        context.draw(shape.image, in: rect)
        context.restoreGState()
    }

    private static func drawRedaction(
        _ mode: RedactionMode,
        geometry: RenderedAnnotation,
        sourceImage: CGImage?,
        rotationDegrees: CGFloat,
        scale: CGFloat
    ) {
        if mode != .solid {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            let filtered = sourceImage.flatMap {
                processedRedactionImage(for: mode, in: geometry.samplingLocalRect, sourceImage: $0, effectRadius: geometry.style.effectRadius)
            }
            drawFilteredRedaction(filtered, rect: geometry.displayRect, rotationDegrees: rotationDegrees, in: context) { focused in
                drawRedactionPreviewImage(focused, sourceSize: geometry.samplingLocalRect.size,
                                          in: geometry.samplingDisplayRect, mode: mode)
            }
        }
        NSGraphicsContext.saveGraphicsState()
        rotatePreviewIfNeeded(degrees: rotationDegrees, around: geometry.displayRect.center)
        if mode == .solid {
            drawSolidRedaction(in: geometry.displayRect, style: geometry.style, scale: scale)
        } else {
            drawRedactionPreviewOutline(for: mode, in: geometry.displayRect, style: geometry.style, scale: scale)
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    nonisolated private static func drawRedactionExport(
        _ mode: RedactionMode,
        geometry: RenderedAnnotation,
        sourceImage: CGImage,
        sourceSamplingRect: CGRect,
        sourceSamplingScale: CGFloat,
        rotationDegrees: CGFloat,
        scale: CGFloat,
        context: CGContext
    ) {
        if mode != .solid {
            let filtered = processedRedactionImage(for: mode, in: sourceSamplingRect, sourceImage: sourceImage,
                                                   effectRadius: geometry.style.effectRadius * sourceSamplingScale)
            drawFilteredRedaction(filtered, rect: geometry.displayRect, rotationDegrees: rotationDegrees, in: context) { focused in
                drawRedactionExportImage(focused, in: geometry.samplingDisplayRect, mode: mode, context: context)
            }
        }
        context.saveGState()
        rotateExportIfNeeded(degrees: rotationDegrees, around: geometry.displayRect.center, context: context)
        if mode == .solid {
            drawSolidRedactionExport(in: geometry.displayRect, style: geometry.style, scale: scale, context: context)
        } else {
            drawRedactionExportOutline(for: mode, in: geometry.displayRect, style: geometry.style, scale: scale, context: context)
        }
        context.restoreGState()
    }

    nonisolated static func drawFilteredRedaction(
        _ filtered: CGImage?, rect: CGRect, rotationDegrees: CGFloat, in context: CGContext,
        draw: (CGImage) -> Void
    ) {
        context.saveGState()
        defer { context.restoreGState() }
        context.addPath(redactionClipPath(in: rect, rotationDegrees: rotationDegrees))
        context.clip()
        if let filtered {
            draw(filtered)
        } else {
            context.setBlendMode(.copy)
            context.setAlpha(1)
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(context.boundingBoxOfClipPath)
        }
    }

    nonisolated private static func redactionClipPath(in rect: CGRect, rotationDegrees: CGFloat) -> CGPath {
        var transform = CGAffineTransform(translationX: rect.midX, y: rect.midY)
            .rotated(by: rotationDegrees * .pi / 180)
            .translatedBy(x: -rect.midX, y: -rect.midY)
        return CGPath(rect: rect, transform: &transform)
    }

    private static func drawSolidRedaction(in displayRect: CGRect, style: AnnotationStyle, scale: CGFloat) {
        let cornerRadius = redactionCornerRadius(scale: scale)
        let path = NSBezierPath(roundedRect: displayRect, xRadius: cornerRadius, yRadius: cornerRadius)
        style.fillColor.nsColor.setFill()
        path.fill()
    }

    nonisolated private static func drawSolidRedactionExport(in displayRect: CGRect, style: AnnotationStyle, scale: CGFloat, context: CGContext) {
        context.saveGState()
        context.setFillColor(style.fillColor.cgColor)
        context.addPath(CGPath(roundedRect: displayRect, cornerWidth: redactionCornerRadius(scale: scale), cornerHeight: redactionCornerRadius(scale: scale), transform: nil))
        context.fillPath()
        context.restoreGState()
    }

    nonisolated private static func processedRedactionImage(for mode: RedactionMode, in localRect: CGRect, sourceImage: CGImage, effectRadius: CGFloat) -> CGImage? {
        let key = processedRedactionCacheKey(mode: mode, localRect: localRect, sourceImage: sourceImage, effectRadius: effectRadius)

        if let cached = processedRedactionCache.image(forKey: key) {
            return cached
        }

        let image: CGImage?

        switch mode {
        case .blur:
            image = makeBlurredRedactionImage(in: localRect, sourceImage: sourceImage, radius: effectRadius)
        case .pixelate:
            image = makePixelatedRedactionImage(in: localRect, sourceImage: sourceImage, scale: effectRadius)
        case .solid:
            return nil
        }

        if let image {
            processedRedactionCache.setImage(image, forKey: key, cost: cacheCost(for: image), sourceImage: sourceImage)
        }

        return image
    }

    private static func drawRedactionPreviewImage(_ image: CGImage, sourceSize: CGSize, in displayRect: CGRect, mode: RedactionMode) {
        let drawImage = {
            NSImage(cgImage: image, size: sourceSize).draw(
                in: displayRect,
                from: .zero,
                operation: .sourceOver,
                fraction: 1,
                respectFlipped: true,
                hints: nil
            )
        }

        if mode == .pixelate {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current?.imageInterpolation = .none
            drawImage()
            NSGraphicsContext.restoreGraphicsState()
        } else {
            drawImage()
        }
    }

    nonisolated private static func drawRedactionExportImage(_ image: CGImage, in displayRect: CGRect, mode: RedactionMode, context: CGContext) {
        context.saveGState()
        if mode == .pixelate {
            context.interpolationQuality = .none
        }
        context.draw(image, in: displayRect)
        context.restoreGState()
    }

    private static func drawRedactionPreviewOutline(for mode: RedactionMode, in displayRect: CGRect, style: AnnotationStyle, scale: CGFloat) {
        let outline = NSBezierPath(
            roundedRect: displayRect,
            xRadius: redactionCornerRadius(scale: scale),
            yRadius: redactionCornerRadius(scale: scale)
        )
        style.strokeColor.nsColor.setStroke()
        outline.lineWidth = style.lineWidth
        let dashPattern = redactionDashPattern(for: mode, scale: scale)
        outline.setLineDash(dashPattern, count: dashPattern.count, phase: 0)
        outline.stroke()
    }

    nonisolated private static func drawRedactionExportOutline(for mode: RedactionMode, in displayRect: CGRect, style: AnnotationStyle, scale: CGFloat, context: CGContext) {
        context.saveGState()
        context.setStrokeColor(style.strokeColor.cgColor)
        context.setLineWidth(style.lineWidth)
        context.setLineDash(phase: 0, lengths: redactionDashPattern(for: mode, scale: scale))
        context.addPath(
            CGPath(
                roundedRect: displayRect,
                cornerWidth: redactionCornerRadius(scale: scale),
                cornerHeight: redactionCornerRadius(scale: scale),
                transform: nil
            )
        )
        context.strokePath()
        context.restoreGState()
    }

    nonisolated private static func redactionDashPattern(for mode: RedactionMode, scale: CGFloat) -> [CGFloat] {
        RedactionRenderStyle.dashPattern(for: mode, scale: scale)
    }

    nonisolated private static func redactionCornerRadius(scale: CGFloat) -> CGFloat {
        RedactionRenderStyle.cornerRadius(scale: scale)
    }

    nonisolated private static func makeBlurredRedactionImage(in localRect: CGRect, sourceImage: CGImage, radius: CGFloat) -> CGImage? {
        makeProcessedRedactionImage(in: localRect, sourceImage: sourceImage, sampleInset: max(radius * 2, 12)) { ciImage in
            guard let filter = CIFilter(name: "CIGaussianBlur") else {
                return nil
            }

            filter.setValue(ciImage.clampedToExtent(), forKey: kCIInputImageKey)
            filter.setValue(radius, forKey: kCIInputRadiusKey)
            return filter.outputImage?.cropped(to: ciImage.extent)
        }
    }

    nonisolated private static func makePixelatedRedactionImage(in localRect: CGRect, sourceImage: CGImage, scale: CGFloat) -> CGImage? {
        makeProcessedRedactionImage(in: localRect, sourceImage: sourceImage, sampleInset: max(scale, 12)) { ciImage in
            guard let filter = CIFilter(name: "CIPixellate") else {
                return nil
            }

            filter.setValue(ciImage, forKey: kCIInputImageKey)
            filter.setValue(scale, forKey: kCIInputScaleKey)
            filter.setValue(CIVector(x: ciImage.extent.midX, y: ciImage.extent.midY), forKey: kCIInputCenterKey)
            return filter.outputImage?.cropped(to: ciImage.extent)
        }
    }

#if DEBUG
    nonisolated static func debugMakeBlurredRedactionImage(in localRect: CGRect, sourceImage: CGImage, radius: CGFloat) -> CGImage? {
        makeBlurredRedactionImage(in: localRect, sourceImage: sourceImage, radius: radius)
    }
#endif

    nonisolated private static func makeProcessedRedactionImage(
        in localRect: CGRect,
        sourceImage: CGImage,
        sampleInset: CGFloat,
        processor: (CIImage) -> CIImage?
    ) -> CGImage? {
        let expandedRect = localRect.insetBy(dx: -sampleInset, dy: -sampleInset).intersection(
            CGRect(origin: .zero, size: CGSize(width: sourceImage.width, height: sourceImage.height))
        )

        guard
            let subimage = sourceImage.gscCropped(topLeftPixelRect: expandedRect),
            let outputImage = processor(CIImage(cgImage: subimage)),
            let processedImage = ciContext.createCGImage(outputImage, from: outputImage.extent)
        else {
            return nil
        }

        return processedImage.gscCropped(
            topLeftPixelRect: localRect.offsetBy(dx: -expandedRect.minX, dy: -expandedRect.minY)
        )
    }

    nonisolated private static func croppedBaseImage(for baseImage: CGImage, crop: CGRect) -> CGImage? {
        let key = croppedImageCacheKey(baseImage: baseImage, crop: crop)

        if let cached = croppedImageCache.image(forKey: key) {
            return cached
        }

        guard let image = baseImage.gscCropped(topLeftPixelRect: crop) else {
            return nil
        }

        croppedImageCache.setImage(image, forKey: key, cost: cacheCost(for: image), sourceImage: baseImage)
        return image
    }

    nonisolated private static func croppedImageCacheKey(baseImage: CGImage, crop: CGRect) -> NSString {
        "\(ObjectIdentifier(baseImage as AnyObject))|\(cacheComponent(crop.minX))|\(cacheComponent(crop.minY))|\(cacheComponent(crop.width))|\(cacheComponent(crop.height))" as NSString
    }

    nonisolated private static func processedRedactionCacheKey(
        mode: RedactionMode,
        localRect: CGRect,
        sourceImage: CGImage,
        effectRadius: CGFloat
    ) -> NSString {
        "\(ObjectIdentifier(sourceImage as AnyObject))|\(mode.rawValue)|\(cacheComponent(localRect.minX))|\(cacheComponent(localRect.minY))|\(cacheComponent(localRect.width))|\(cacheComponent(localRect.height))|\(cacheComponent(effectRadius))" as NSString
    }

    nonisolated private static func cacheCost(for image: CGImage) -> Int {
        image.bytesPerRow * image.height
    }

    nonisolated private static func cacheComponent(_ value: CGFloat) -> String {
        String(value.native.bitPattern)
    }

    nonisolated private static func previewAttributedText(
        _ text: String,
        font: NSFont,
        color: RGBAColor,
        alignment: NSTextAlignment? = nil,
        lineBreakMode: NSLineBreakMode? = nil
    ) -> NSAttributedString {
        let key = previewAttributedTextCacheKey(
            text: text,
            font: font,
            color: color,
            alignment: alignment,
            lineBreakMode: lineBreakMode
        )

        if let cached = previewAttributedTextCache.attributedText(forKey: key) {
            return cached
        }

        var attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor(cgColor: color.cgColor) ?? .clear
        ]

        if let alignment, let lineBreakMode {
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.alignment = alignment
            paragraphStyle.lineBreakMode = lineBreakMode
            attributes[.paragraphStyle] = paragraphStyle
        }

        let attributedText = NSAttributedString(string: text, attributes: attributes)
        previewAttributedTextCache.setAttributedText(
            attributedText,
            forKey: key,
            cost: max(text.utf16.count * MemoryLayout<UInt16>.size, 1) + 256
        )
        return attributedText
    }

    private static func drawCenteredText(_ text: String, in rect: CGRect, font: NSFont, color: RGBAColor) {
        let attributed = previewAttributedText(text, font: font, color: color)
        let size = attributed.size()
        attributed.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
    }

    nonisolated private static func previewAttributedTextCacheKey(
        text: String,
        font: NSFont,
        color: RGBAColor,
        alignment: NSTextAlignment?,
        lineBreakMode: NSLineBreakMode?
    ) -> NSString {
        [
            text,
            font.fontName,
            cacheComponent(font.pointSize),
            colorCacheKey(color),
            alignment.map { String($0.rawValue) } ?? "nil",
            lineBreakMode.map { String($0.rawValue) } ?? "nil"
        ].joined(separator: "|") as NSString
    }

    nonisolated private static func colorCacheKey(_ color: RGBAColor) -> String {
        [
            cacheComponent(color.red),
            cacheComponent(color.green),
            cacheComponent(color.blue),
            cacheComponent(color.alpha)
        ].joined(separator: "|")
    }

    private static func rotatePreviewIfNeeded(degrees: CGFloat, around center: CGPoint) {
        guard degrees != 0 else {
            return
        }

        let transform = NSAffineTransform()
        transform.translateX(by: center.x, yBy: center.y)
        transform.rotate(byDegrees: degrees)
        transform.translateX(by: -center.x, yBy: -center.y)
        transform.concat()
    }

    nonisolated private static func rotateExportIfNeeded(degrees: CGFloat, around center: CGPoint, context: CGContext) {
        guard degrees != 0 else {
            return
        }

        context.translateBy(x: center.x, y: center.y)
        context.rotate(by: degrees * .pi / 180)
        context.translateBy(x: -center.x, y: -center.y)
    }

    nonisolated private static func scaled(_ value: CGFloat, by scale: CGFloat) -> CGFloat {
        value * scale
    }

    nonisolated private static func previewProjection(for baseImage: CGImage, canvasRect: CGRect) -> DocumentProjection? {
        let documentRect = CGRect(origin: .zero, size: CGSize(width: baseImage.width, height: baseImage.height))
        guard documentRect.width > 0, documentRect.height > 0,
              canvasRect.width > 0, canvasRect.height > 0 else {
            return nil
        }

        return DocumentProjection(sourceDocumentRect: documentRect, destinationBounds: canvasRect)
    }

    nonisolated private static func renderProjection(for crop: CGRect) -> DocumentProjection {
        DocumentProjection(sourceDocumentRect: crop, destinationBounds: CGRect(origin: .zero, size: crop.size))
    }

    nonisolated private static func displayScale(for projection: DocumentProjection) -> CGFloat {
        let scaleX = projection.destinationBounds.width / projection.sourceDocumentRect.width
        let scaleY = projection.destinationBounds.height / projection.sourceDocumentRect.height
        return max(min(scaleX, scaleY), .leastNonzeroMagnitude)
    }

    nonisolated private static func mapPoint(_ point: CGPoint, using projection: DocumentProjection) -> CGPoint {
        projection.destinationPoint(fromDocumentPoint: point)
    }

    nonisolated private static func mapRect(_ rect: CGRect, using projection: DocumentProjection) -> CGRect {
        projection.destinationRect(fromDocumentRect: rect)
    }

    nonisolated private static func exportPoint(for point: CGPoint, using projection: DocumentProjection) -> CGPoint {
        projection.contextPoint(fromDocumentPoint: point)
    }

    nonisolated private static func exportRect(for rect: CGRect, using projection: DocumentProjection) -> CGRect {
        projection.contextRect(fromDocumentRect: rect)
    }

    nonisolated private static func exportFont(size: CGFloat, bold: Bool = false) -> CTFont {
        let key = exportFontCacheKey(size: size, bold: bold)
        exportCacheLock.lock()
        defer { exportCacheLock.unlock() }

        if let cached = exportFontCache[key] {
            return cached
        }

        let fontName = bold ? "Helvetica-Bold" : "Helvetica"
        let font = CTFontCreateWithName(fontName as CFString, size, nil)
        exportFontCache[key] = font
        return font
    }

    nonisolated private static func exportFontCacheKey(size: CGFloat, bold: Bool) -> NSString {
        let fontName = bold ? "Helvetica-Bold" : "Helvetica"
        return "\(fontName)|\(cacheComponent(size))" as NSString
    }

    nonisolated private static func exportParagraphStyle(for alignment: NSTextAlignment) -> NSParagraphStyle {
        let key = "\(alignment.rawValue)" as NSString
        exportCacheLock.lock()
        defer { exportCacheLock.unlock() }

        if let cached = exportParagraphStyleCache[key] {
            return cached
        }

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = alignment
        paragraphStyle.lineBreakMode = .byWordWrapping
        exportParagraphStyleCache[key] = paragraphStyle
        return paragraphStyle
    }

    nonisolated private static func drawAttributedTextExport(_ text: String, in rect: CGRect, font: CTFont, color: CGColor, alignment: NSTextAlignment, context: CGContext) {
        guard !text.isEmpty, rect.width > 0, rect.height > 0 else {
            return
        }

        let paragraphStyle = exportParagraphStyle(for: alignment)

        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            .paragraphStyle: paragraphStyle
        ]
        let attributed = NSAttributedString(string: text, attributes: attributes)
        let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        let path = CGPath(rect: rect, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(0, attributed.length), path, nil)

        context.saveGState()
        CTFrameDraw(frame, context)
        context.restoreGState()
    }

    nonisolated private static func drawCenteredTextExport(_ text: String, in rect: CGRect, font: CTFont, color: CGColor, context: CGContext) {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let origin = CGPoint(
            x: rect.midX - bounds.width / 2 - bounds.minX,
            y: rect.midY - bounds.height / 2 - bounds.minY
        )

        context.saveGState()
        context.textPosition = origin
        CTLineDraw(line, context)
        context.restoreGState()
    }
}

nonisolated private final class CachedCGImage {
    let image: CGImage
    let sourceImage: CGImage

    init(_ image: CGImage, sourceImage: CGImage) {
        self.image = image
        self.sourceImage = sourceImage
    }
}

nonisolated private final class CachedAttributedText {
    let attributedText: NSAttributedString

    init(_ attributedText: NSAttributedString) {
        self.attributedText = attributedText
    }
}

nonisolated private final class RenderImageCache: @unchecked Sendable {
    private let cache = NSCache<NSString, CachedCGImage>()

    init(totalCostLimit: Int) {
        cache.totalCostLimit = totalCostLimit
    }

    func image(forKey key: NSString) -> CGImage? {
        cache.object(forKey: key)?.image
    }

    func setImage(_ image: CGImage, forKey key: NSString, cost: Int, sourceImage: CGImage) {
        // Keys include the source object's identity. Keep that source alive
        // while cached so a later image cannot reuse its address and pixels.
        let sourceCost = sourceImage.bytesPerRow * sourceImage.height
        cache.setObject(CachedCGImage(image, sourceImage: sourceImage), forKey: key, cost: cost + sourceCost)
    }
}

nonisolated private final class RenderAttributedTextCache: @unchecked Sendable {
    private let cache = NSCache<NSString, CachedAttributedText>()

    init(totalCostLimit: Int) {
        cache.totalCostLimit = totalCostLimit
    }

    func attributedText(forKey key: NSString) -> NSAttributedString? {
        cache.object(forKey: key)?.attributedText
    }

    func setAttributedText(_ attributedText: NSAttributedString, forKey key: NSString, cost: Int) {
        cache.setObject(CachedAttributedText(attributedText), forKey: key, cost: cost)
    }
}
