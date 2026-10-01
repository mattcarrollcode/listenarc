import SwiftUI

/// First run: what ListenArc does, where it does it, and adding the first
/// shows. Shown once, to someone with no shows yet.
struct WelcomeView: View {
    @Environment(AppModel.self) private var app
    @State private var page = 0

    var body: some View {
        TabView(selection: $page) {
            promise.tag(0)
            privacy.tag(1)
            shows.tag(2)
        }
        .tabViewStyle(.page(indexDisplayMode: .always))
        .indexViewStyle(.page(backgroundDisplayMode: .interactive))
        .background(Palette.ground.ignoresSafeArea())
    }

    private var promise: some View {
        WelcomePage {
            ArcMark(line: Palette.text.opacity(0.85), hatch: Palette.hatch,
                    arc: Palette.highlighter)
                .frame(width: 92)
            Text("Podcasts,\nminus the ads.")
                .font(.brandDisplay(44))
                .foregroundStyle(Palette.text)
            Text("ListenArc gets every episode ready before you press play, and lifts the playhead over each ad so you only hear the show.")
                .font(.body)
                .foregroundStyle(Palette.secondary)
            SkipDemo(lineColor: Palette.hatch, travelColor: Palette.highlighter)
                .frame(height: 96)
                .padding(.top, 8)
        } footer: {
            Button("Continue") { withAnimation { page = 1 } }
                .buttonStyle(.brandFilled)
        }
    }

    private var privacy: some View {
        WelcomePage {
            Text("It all happens on your iPhone.")
                .font(.brandDisplay(38))
                .foregroundStyle(Palette.text)
            Text("There is no ListenArc account or server. Episodes are prepared on this iPhone, and optional sync goes through your own iCloud or straight between your devices.")
                .font(.body)
                .foregroundStyle(Palette.secondary)
            VStack(alignment: .leading, spacing: 18) {
                WelcomePoint(image: Image(systemName: "arrow.down.circle"),
                             title: "Downloaded ahead",
                             detail: "Episodes you queue are fetched while you're away.")
                WelcomePoint(image: Image("GlyphTranscript").renderingMode(.template),
                             title: "Transcribed on device",
                             detail: "With Apple's speech models, never uploaded.")
                WelcomePoint(image: Image("GlyphArcSkip").renderingMode(.template),
                             title: "Ads found and skipped",
                             detail: "You can see each one, and undo any skip.")
                WelcomePoint(image: Image("GlyphChapterTicks").renderingMode(.template),
                             title: "Chapters for every episode",
                             detail: "From the publisher, or written from the transcript.")
            }
            .padding(.top, 10)
        } footer: {
            Button("Continue") { withAnimation { page = 2 } }
                .buttonStyle(.brandFilled)
        }
    }

    private var shows: some View {
        @Bindable var app = app
        return WelcomePage {
            Text("Add your shows.")
                .font(.brandDisplay(38))
                .foregroundStyle(Palette.text)
            Text("Search for a show, or bring your subscriptions from another podcast app.")
                .font(.body)
                .foregroundStyle(Palette.secondary)
            VStack(spacing: 12) {
                Button {
                    finish(openSearch: true)
                } label: {
                    Label("Search for a show", systemImage: "magnifyingglass")
                }
                .buttonStyle(.brandFilled)
                OPMLImportButton(title: "Import from another app") { finish(openSearch: false) }
                    .font(.body.weight(.semibold))
                    .padding(.vertical, 12)
            }
            .padding(.top, 8)
            Toggle(isOn: $app.autoPrepareQueuedEpisodes) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Prepare queued episodes automatically")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Palette.text)
                    Text("Download, transcribe, and find ads for everything in the Queue.")
                        .font(.footnote)
                        .foregroundStyle(Palette.secondary)
                }
            }
            .padding(.top, 12)
        } footer: {
            Button("Start listening") { finish(openSearch: false) }
                .font(.body.weight(.semibold))
                .foregroundStyle(Palette.secondary)
        }
    }

    private func finish(openSearch: Bool) {
        if openSearch { app.requestsSearch = true }
        app.hasSeenWelcome = true
    }
}

private struct WelcomePage<Content: View, Footer: View>: View {
    @ViewBuilder var content: Content
    @ViewBuilder var footer: Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    content
                }
                .padding(.top, 48)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            footer
                .frame(maxWidth: .infinity)
                .padding(.bottom, 48)
        }
        .padding(.horizontal, 28)
    }
}

private struct WelcomePoint: View {
    let image: Image
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            image
                .font(.title3)
                .foregroundStyle(Palette.highlighter)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Palette.text)
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
