//
//  FullscreenNotification.swift
//  MeetingBar
//
//  Created by Andrii Leitsius on 31.07.2023.
//  Copyright © 2023 Andrii Leitsius. All rights reserved.
//

import Defaults
import SwiftUI

enum FullscreenNotificationAction: Equatable {
    case dismiss
    case snooze
    case join
}

struct FullscreenNotificationPresentation: Equatable {
    let actions: [FullscreenNotificationAction]

    static func make(for event: MBEvent) -> FullscreenNotificationPresentation {
        FullscreenNotificationPresentation(
            actions: event.meetingLink == nil ? [.dismiss, .snooze] : [.dismiss, .snooze, .join]
        )
    }
}

struct FullscreenNotification: View {
    var event: MBEvent
    /// Weak: the window owns this view through its NSHostingView, so a strong
    /// back-reference kept every closed alert (and its backing store) alive.
    weak var window: NSWindow?
    /// Called with the chosen delay when the user snoozes the alert.
    var onSnooze: @MainActor (MBEvent, TimeInterval) -> Void

    @State private var snoozeMinutes = FullscreenNotificationSnoozeOptions.defaultMinutes

    init(
        event: MBEvent,
        window: NSWindow?,
        onSnooze: @escaping @MainActor (MBEvent, TimeInterval) -> Void = { _, _ in }
    ) {
        self.event = event
        self.window = window
        self.onSnooze = onSnooze
    }

    var body: some View {
        let presentation = FullscreenNotificationPresentation.make(for: event)

        ZStack {
            Rectangle.semiOpaqueWindow()
            VStack {
                HStack {
                    Image(nsImage: getIconForMeetingService(event.meetingLink?.service))
                        .resizable().frame(width: 25, height: 25)
                    Text(event.title).font(.title)
                }
                VStack(spacing: 10) {
                    Text(getEventDateString(event))
                }.padding(15)

                // display location of the event, very useful if you
                // have a lot of meetings in a building with a lot of meeting rooms
                if let location = event.location {
                    VStack(spacing: 10) {
                        Text(location)
                    }.padding(15)
                }

                HStack(spacing: 30) {
                    Button(action: dismiss) {
                        Text("fullscreen_notification_dismiss_action".loco())
                            .padding(.vertical, 5)
                            .padding(.horizontal, 20)
                    }
                    if presentation.actions.contains(.snooze) {
                        HStack(spacing: 8) {
                            Button(action: snooze) {
                                Text("fullscreen_notification_snooze_action".loco())
                                    .padding(.vertical, 5)
                                    .padding(.horizontal, 20)
                            }
                            // Segmented rather than a pop-up menu: a menu opens in
                            // its own window, which could be ordered below this
                            // `.screenSaver`-level alert and become unreachable.
                            Picker(
                                "fullscreen_notification_snooze_action".loco(),
                                selection: $snoozeMinutes
                            ) {
                                ForEach(
                                    FullscreenNotificationSnoozeOptions.minutes, id: \.self
                                ) { minutes in
                                    Text(
                                        "fullscreen_notification_snooze_duration".loco(
                                            String(minutes))
                                    ).tag(minutes)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .fixedSize()
                        }
                    }
                    if presentation.actions.contains(.join) {
                        Button(action: joinEvent) {
                            Text("notifications_meetingbar_join_event_action".loco()).padding(
                                .vertical, 5
                            ).padding(.horizontal, 25)
                        }
                        .background(Color.accentColor)
                        .cornerRadius(5)
                    }
                }
            }
        }
        .colorScheme(.dark)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func dismiss() {
        window?.close()
    }

    func snooze() {
        onSnooze(event, FullscreenNotificationSnoozeOptions.interval(minutes: snoozeMinutes))
        window?.close()
    }

    func joinEvent() {
        MeetingOpener.open(event: event)
        window?.close()
    }
}

public extension View {
    static func semiOpaqueWindow() -> some View {
        VisualEffect()
            .ignoresSafeArea()
    }
}

struct VisualEffect: NSViewRepresentable {
    func makeNSView(context _: Context) -> NSView {
        let view = NSVisualEffectView()
        view.material = .underWindowBackground
        view.blendingMode = .withinWindow
        view.state = .active
        return view
    }

    func updateNSView(_: NSView, context _: Context) {}
}

#if DEBUG
#Preview {
    FullscreenNotification(event: generateFakeEvent(), window: nil)
}
#endif
