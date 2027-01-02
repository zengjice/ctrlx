import SFSymbolsMacro
import SwiftUI

/// This `enum` should contain all SFSymbols used in the project.
/// When using an SFSymbol that does not exist on this list add it,
/// making sure the list is always in alphabetical order.
/// To use an `enum` case as an image use `Symbols.gear.image` for example.
@SFSymbol
public enum Symbols: String {
    // swiftformat:sort:begin
    case annotationArrow = "arrow.up.right"
    case annotationRectangle = "rectangle"
    case annotationUndo = "arrow.uturn.backward"

    case antenna2Bars = "antenna.radiowaves.left.and.right"
    case archivebox = "archivebox"
    case arrowClockwise = "arrow.clockwise"
    case arrowDown = "arrow.down"
    case arrowDownCircle = "arrow.down.circle"
    case arrowDownRightAndArrowUpLeft = "arrow.down.right.and.arrow.up.left"
    case arrowLeft = "arrow.left"
    case arrowRight = "arrow.right"
    case arrowRightToLineCompact = "arrow.right.to.line.compact"
    case arrowTriangleBranch = "arrow.triangle.branch"
    case arrowTurnLeftUp = "arrow.turn.left.up"
    case arrowUp = "arrow.up"
    case arrowUpArrowDown = "arrow.up.arrow.down"
    case arrowUpCircleFill = "arrow.up.circle.fill"
    case arrowUpLeftAndArrowDownRight = "arrow.up.left.and.arrow.down.right"
    case arrowUpRightSquare = "arrow.up.right.square"
    case arrowUturnBackwardCircle = "arrow.uturn.backward.circle"
    case bellBadgeFill = "bell.badge.fill"
    case bellFill = "bell.fill"
    case bolt
    case boltFill = "bolt.fill"

    case bookmark = "bookmark"
    case bookmarkFill = "bookmark.fill"
    case bubbleLeftAndExclamationmarkBubbleRight = "bubble.left.and.exclamationmark.bubble.right"
    case calendar
    case camera
    case car
    case chartBarXaxis = "chart.bar.xaxis"
    case chartLineUptrendXyaxis = "chart.line.uptrend.xyaxis"
    case checkmark
    case checkmarkCircle = "checkmark.circle"
    case checkmarkCircleFill = "checkmark.circle.fill"
    case checkmarkSquareFill = "checkmark.square.fill"
    case chevronDown = "chevron.down"
    case chevronLeft = "chevron.left"
    case chevronLeft2 = "chevron.left.2"
    case chevronRight = "chevron.right"
    case chevronRight2 = "chevron.right.2"
    case chevronUp = "chevron.up"
    case circle
    case circleLefthalfFilled = "circle.lefthalf.filled"
    case clockCircle = "clock.circle"
    case control = "control"
    case deleteForward = "delete.forward"
    case docBadgeGearshapeFill = "doc.badge.gearshape.fill"
    case docOnClipboard = "doc.on.clipboard"
    case docOnDoc = "doc.on.doc"
    case docPlaintextFill = "doc.plaintext.fill"
    case docTextFill = "doc.text.fill"
    case docZipper = "doc.zipper"
    case ellipsis
    case ellipsisCircle = "ellipsis.circle"
    case exclamationmarkCircleFill = "exclamationmark.circle.fill"
    case exclamationmarkTriangle = "exclamationmark.triangle"
    case eye
    case eyeSlash = "eye.slash"
    case faceSmiling = "face.smiling"
    case figureRun = "figure.run"
    case flag
    case flowchart
    case folder
    case folderBadgeGearshape = "folder.badge.gearshape"
    case folderBadgeMinus = "folder.badge.minus"
    case folderBadgePlus = "folder.badge.plus"
    case folderFill = "folder.fill"
    case forkKnife = "fork.knife"
    case gaugeWithDotsNeedle50percent = "gauge.with.dots.needle.50percent"
    case gearshape
    case gearshapeFill = "gearshape.fill"
    case globe
    case handDraw = "hand.draw"
    case handsAndSparklesFill = "hands.and.sparkles.fill"
    case handTapFill = "hand.tap.fill"
    case highlighter
    case hourglass = "hourglass"
    case house
    case infoCircle = "info.circle"
    case iphone
    case keyboard
    case keyboardChevronCompactDown = "keyboard.chevron.compact.down"
    case laptopcomputer
    case largecircleFillCircle = "largecircle.fill.circle"
    case leaf
    case lightbulb
    case line3Horizontal = "line.3.horizontal"
    case linkCircle = "link.circle"
    case linkCircleFill = "link.circle.fill"
    case listBulletClipboard = "list.bullet.clipboard"
    case lockFill = "lock.fill"
    case lockOpenFill = "lock.open.fill"
    case lockTriangleBadgeExclamationmark = "lock.trianglebadge.exclamationmark"
    case macwindow
    case magnifyingglass
    case mic
    case micFill = "mic.fill"
    case minus
    case minusCircleFill = "minus.circle.fill"
    case moonFill = "moon.fill"
    case noteText = "note.text"
    case noteTextBadgePlus = "note.text.badge.plus"
    case number
    case option = "option"
    case paintpalette
    case paperclip
    case paperplaneFill = "paperplane.fill"
    case pause
    case pauseCircleFill = "pause.circle.fill"
    case pencil
    case pencilLine = "pencil.line"
    case photo
    case photoBadgePlus = "photo.badge.plus"
    case pin
    case pinFill = "pin.fill"
    case pinSlash = "pin.slash"
    case play
    case playFill = "play.fill"
    case plus
    case plusCircleFill = "plus.circle.fill"
    case puzzlepiece
    case qrcode
    case questionmark
    case questionmarkCircle = "questionmark.circle"
    case rectangleBadgeMinus = "rectangle.badge.minus"
    case rectangleSplit1x2Fill = "rectangle.split.1x2.fill"
    case rectangleSplit2x1 = "rectangle.split.2x1"
    case rectangleSplit2x1Fill = "rectangle.split.2x1.fill"
    case rectangleStack = "rectangle.stack"
    case rectangleStackBadgeMinus = "rectangle.stack.badge.minus"
    case rectangleStackBadgePlus = "rectangle.stack.badge.plus"
    case rectangleStackFill = "rectangle.stack.fill"
    case shield
    case sidebarLeft = "sidebar.left"
    case sliderHorizontal3 = "slider.horizontal.3"
    case sparkles
    case speakerSlashFill = "speaker.slash.fill"
    case speakerWave2Fill = "speaker.wave.2.fill"
    case square
    case squareAndArrowUp = "square.and.arrow.up"
    case squareFill = "square.fill"
    case stopCircleFill = "stop.circle.fill"
    case stopFill = "stop.fill"
    case terminal
    case textBubbleFill = "text.bubble.fill"
    case trash
    case trayAndArrowDown = "tray.and.arrow.down"
    case wandAndStars = "wand.and.stars"
    case wifi
    case wifiSlash = "wifi.slash"
    case wrenchAndScrewdriver = "wrench.and.screwdriver"
    case xmark
    case xmarkCircle = "xmark.circle"
    case xmarkCircleFill = "xmark.circle.fill"
    // swiftformat:sort:end
}

#if canImport(UIKit)
    import UIKit

    public extension Symbols {
        /// Renders this symbol as a `UIImage` using the provided symbol configuration.
        func uiImage(configuration: UIImage.SymbolConfiguration? = nil) -> UIImage? {
            // swiftlint:disable:next custom_sf_symbols
            UIImage(systemName: rawValue, withConfiguration: configuration)
        }
    }
#endif
