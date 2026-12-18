import MirrorCore
import SwiftUI

/// A scaled illustration, not a preview of the device's screen.
struct DeviceArtwork: View {
    let platform: Platform
    var height: CGFloat

    var body: some View {
        let rim = height * 0.036
        let radius = height * (platform == .ios ? 0.105 : 0.077)
        DeviceWallpaper(teal: platform == .android)
            .clipShape(RoundedRectangle(cornerRadius: radius - rim, style: .continuous))
            .overlay(alignment: .top) {
                Capsule().fill(.black)
                    .frame(width: height * (platform == .ios ? 0.15 : 0.034), height: height * 0.034)
                    .padding(.top, height * 0.022)
            }
            .padding(rim)
            .frame(width: height * 0.5, height: height)
            .background(Color(white: 0.07), in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(.linearGradient(colors: [.gray, .white, .gray], startPoint: .topLeading, endPoint: .bottomTrailing),
                                  lineWidth: max(0.5, rim * 0.34))
            }
            .shadow(color: .black.opacity(0.16), radius: height * 0.045, y: height * 0.03)
            .accessibilityHidden(true)
    }
}

struct ConnectionArtwork: View {
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            VStack(spacing: 0) {
                DeviceWallpaper(teal: false)
                    .frame(width: 174, height: 109)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .padding(5)
                    .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.gray, lineWidth: 1))
                Capsule().fill(.linearGradient(colors: [Color(white: 0.9), Color(white: 0.54)], startPoint: .top, endPoint: .bottom))
                    .frame(width: 216, height: 7)
            }
            .shadow(color: .black.opacity(0.14), radius: 7, y: 6)
            DeviceArtwork(platform: .ios, height: 96).offset(y: 6)
        }
        .padding(10).accessibilityHidden(true)
    }
}

private struct DeviceWallpaper: View {
    let teal: Bool

    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let deep = teal ? Color(red: 0.01, green: 0.25, blue: 0.34) : Color(red: 0.1, green: 0.14, blue: 0.54)
            let mid = teal ? Color.mint : Color(red: 0.23, green: 0.43, blue: 1)
            let light = teal ? Color(red: 0.77, green: 1, blue: 0.79) : Color(red: 0.63, green: 0.95, blue: 1)
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .linearGradient(
                Gradient(colors: [light, mid, deep]), startPoint: .zero, endPoint: CGPoint(x: w, y: h * 0.72)))
            for i in 0..<3 {
                let y = CGFloat(i) * h * 0.19
                var wave = Path()
                wave.move(to: CGPoint(x: 0, y: h * 0.52 + y))
                wave.addCurve(to: CGPoint(x: w, y: h * 0.03 + y),
                              control1: CGPoint(x: 0.43 * w, y: h * 0.73 + y),
                              control2: CGPoint(x: 0.58 * w, y: 0.13 * h + y))
                wave.addLine(to: CGPoint(x: w, y: h))
                wave.addLine(to: CGPoint(x: 0, y: h))
                wave.closeSubpath()
                context.fill(wave, with: .linearGradient(Gradient(colors: [light, mid, deep]),
                    startPoint: CGPoint(x: w * 0.94, y: y), endPoint: CGPoint(x: w * 0.24, y: y + h * 0.62)))
            }
        }
    }
}
