import SwiftUI

enum FirstRunFeature {
    case recommendations, channels, reviews, sound

    static var isPhone: Bool {
        #if os(iOS)
        PlaybackHaptics.isPhone
        #else
        false
        #endif
    }

    var color: Color {
        switch self {
        case .recommendations: Color(red: 0.41, green: 0.27, blue: 0.66)
        case .channels: Color(red: 0.55, green: 0.23, blue: 0.14)
        case .reviews: Color(red: 0.17, green: 0.40, blue: 0.32)
        case .sound: Color(red: 0.26, green: 0.33, blue: 0.72)
        }
    }
}

/// Static examples with the same proportions on a phone, a landscape iPad and a TV.
/// The localized slide copy carries the information for VoiceOver.
struct FirstRunOnboardingPreview: View {
    let feature: FirstRunFeature

    private let width: CGFloat = 600
    private let height: CGFloat = 394

    var body: some View {
        GeometryReader { area in
            preview
                .frame(width: width, height: height)
                .background {
                    Color(red: 0.07, green: 0.07, blue: 0.09)
                    RadialGradient(colors: [feature.color.opacity(0.85), .clear],
                                   center: .topTrailing, startRadius: 4, endRadius: 550)
                }
                .clipShape(.rect(cornerRadius: 32))
                .overlay { RoundedRectangle(cornerRadius: 32).strokeBorder(.white.opacity(0.16)) }
                .foregroundStyle(.white)
                .scaleEffect(area.size.width / width, anchor: .topLeading)
                .frame(width: area.size.width, height: area.size.height, alignment: .topLeading)
        }
        .aspectRatio(width / height, contentMode: .fit)
        .environment(\.layoutDirection, .leftToRight)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var preview: some View {
        switch feature {
        case .recommendations: recommendations
        case .channels: channels
        case .reviews: reviews
        case .sound: player
        }
    }

    private enum Film: CaseIterable {
        case lighthouse, train, mountain

        var image: ImageResource {
            switch self {
            case .lighthouse: .firstRunLighthouse
            case .train: .firstRunTrain
            case .mountain: .firstRunMountain
            }
        }

        var title: LocalizedStringKey {
            switch self {
            case .lighthouse: "firstRun.preview.lighthouse"
            case .train: "firstRun.preview.train"
            case .mountain: "firstRun.preview.mountain"
            }
        }
    }

    private var recommendations: some View {
        VStack(alignment: .leading, spacing: 22) {
            Group {
                #if os(macOS)
                Label("home.mobile.recommended", systemImage: "film.stack")
                #else
                Label("firstRun.preview.prompt", systemImage: "sparkles")
                #endif
            }
            .font(.system(size: 21, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.white.opacity(0.14), in: .capsule)

            HStack(alignment: .top, spacing: 14) {
                ForEach(Film.allCases, id: \.self) { film in
                    VStack(alignment: .leading, spacing: 10) {
                        still(film.image, width: 168, height: 224, radius: 14)
                        Text(film.title)
                            .font(.system(size: 19, weight: .semibold))
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(32)
    }

    private var channels: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                Image(systemName: "tv.fill")
                    .font(.system(size: 22, weight: .semibold))
                Text("firstRun.channels.title")
                    .font(.system(size: 27, weight: .bold))
                    .lineLimit(1)
                Spacer(minLength: 10)
                Label("firstRun.preview.onAir", systemImage: "circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color(red: 0.65, green: 0.20, blue: 0.14), in: .capsule)
            }

            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 12) {
                    guideProgram(.train, time: "20:00", isOnAir: true)
                    guideProgram(.lighthouse, time: "21:30", isOnAir: false)
                    guideProgram(.mountain, time: "23:00", isOnAir: false)
                }
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.18))
                    Capsule().fill(.orange).frame(width: 106)
                }
                .frame(height: 4)
            }
            .padding(18)
            .background(.black.opacity(0.40), in: .rect(cornerRadius: 22))
            .overlay { RoundedRectangle(cornerRadius: 22).strokeBorder(.white.opacity(0.14)) }
        }
        .padding(36)
    }

    private func guideProgram(_ film: Film, time: String, isOnAir: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: time)
                .font(.system(size: 16, weight: .medium, design: .monospaced))
                .foregroundStyle(isOnAir ? Color.orange : .white.opacity(0.68))
            still(film.image, width: 156, height: 88, radius: 10)
                .overlay {
                    if isOnAir { RoundedRectangle(cornerRadius: 10).strokeBorder(.orange, lineWidth: 2) }
                }
            Text(film.title)
                .font(.system(size: 17, weight: .semibold))
                .lineLimit(1)
        }
        .frame(width: 156, alignment: .leading)
    }

    private var reviews: some View {
        ZStack(alignment: .bottomLeading) {
            still(.firstRunMountain, width: width, height: height, radius: 0)
            LinearGradient(colors: [.clear, .black.opacity(0.86)], startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 17) {
                HStack {
                    Text(Film.mountain.title)
                        .font(.system(size: 30, weight: .bold))
                        .lineLimit(1)
                    Spacer(minLength: 12)
                    Label {
                        Text(verbatim: "9/10")
                    } icon: {
                        Image(systemName: "star.fill").foregroundStyle(.yellow)
                    }
                    .font(.system(size: 22, weight: .semibold))
                }
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 34))
                        .foregroundStyle(Color(red: 0.66, green: 0.79, blue: 0.69))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("firstRun.preview.reviewer")
                            .font(.system(size: 17, weight: .semibold))
                        Text("firstRun.preview.review")
                            .font(.system(size: 19))
                            .foregroundStyle(.white.opacity(0.82))
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(24)
            .background(Color(red: 0.10, green: 0.14, blue: 0.13).opacity(0.94), in: .rect(cornerRadius: 22))
            .overlay { RoundedRectangle(cornerRadius: 22).strokeBorder(.white.opacity(0.18)) }
            .padding(30)
        }
    }

    private var player: some View {
        ZStack(alignment: .bottom) {
            still(.firstRunStorm, width: width, height: height, radius: 0)
            LinearGradient(colors: [.clear, .black.opacity(0.88)], startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 15) {
                HStack(spacing: 14) {
                    Image(systemName: "waveform")
                    Text(verbatim: "TrueHD Atmos · DTS:X").lineLimit(1)
                    Spacer(minLength: 6)
                    if FirstRunFeature.isPhone {
                        Image(systemName: "iphone.radiowaves.left.and.right")
                    } else {
                        Image(systemName: "hifispeaker.2.fill")
                    }
                }
                .font(.system(size: 20, weight: .semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(.black.opacity(0.53), in: .rect(cornerRadius: 12))

                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.30)).frame(height: 5)
                    Capsule().fill(.white).frame(width: 181, height: 5)
                    Circle().fill(.white).frame(width: 14, height: 14).offset(x: 174)
                }

                HStack {
                    Image(systemName: "play.fill").font(.system(size: 20, weight: .semibold))
                    Text(verbatim: "24:18").font(.system(size: 16, weight: .medium, design: .monospaced))
                    Spacer()
                    Image(systemName: "captions.bubble").font(.system(size: 22))
                }
            }
            .padding(29)
        }
    }

    private func still(_ image: ImageResource, width: CGFloat, height: CGFloat, radius: CGFloat) -> some View {
        Image(image)
            .resizable()
            .scaledToFill()
            .frame(width: width, height: height)
            .clipShape(.rect(cornerRadius: radius))
    }
}
