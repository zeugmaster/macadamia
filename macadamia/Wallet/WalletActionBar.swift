import CoreNFC
import SwiftUI

/// Receive menu, scanner and send menu of the wallet home.
struct WalletActionBar: View {
    @Binding var destination: WalletView.Destination?
    let onError: (Error) -> Void

    private let buttonCornerRadius = 20.0

    var body: some View {
        HStack(alignment: .center) {
            // MARK: BUTTON "RECEIVE" -
            Templates.Menu(
                configuration: {
                    $0.popoverAnchor = .bottom
                    $0.originAnchor = .top
                    $0.backgroundColor = Color.black.opacity(0.5)
                }
            ) {
                Templates.MenuItem {
                    destination = .reqView
                } label: { fade in
                    menuButtonLabel(title: String(localized: "Request"),
                                    subtitle: String(localized: "Create Payment Request"),
                                    imageSystemName: "wallet.pass",
                                    fade: fade)
                }
                .background(Color.black)
                Templates.MenuItem {
                    destination = .receive(urlString: nil)
                } label: { fade in
                    menuButtonLabel(title: String(localized: "Ecash"),
                                    subtitle: String(localized: "Scan or paste a token"),
                                    imageSystemName: "qrcode",
                                    fade: fade)
                }
                .background(Color.black)
                Templates.MenuItem {
                    destination = .mint
                } label: { fade in
                    menuButtonLabel(title: String(localized: "Deposit"),
                                    subtitle: String(localized: "Add funds"),
                                    imageSystemName: "bolt.fill",
                                    fade: fade)
                }
                .background(Color.black)
            } label: { fade in
                menuLabel(imageName: "arrow.down", text: String(localized: "Receive"), fade: fade)
            }
            
            // MARK: - SCANNER
            InputViewModalButton(inputTypes: [.bolt11Invoice, .bolt12Offer, .token, .creq, .lightningAddress, .lnurlPay, .merchantCode, .bitcoinAddress]) {
                Image(systemName: "qrcode")
                    .font(.largeTitle)
                    .padding(16)
                    .background(Color.secondary.opacity(0.3))
                    .cornerRadius(buttonCornerRadius)
                    .overlay(
                        RoundedRectangle(cornerRadius: buttonCornerRadius)
                            .stroke(
                                LinearGradient(
                                    colors: [Color.gray.opacity(0.6), Color.gray.opacity(0.2)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 1
                            )
                    )
            } onResult: { result in
                switch result.type {
                case .bolt11Invoice:
                    destination = .melt(invoice: result.payload)
                case .bolt12Offer:
                    destination = .offer(result.payload)
                case .token:
                    destination = .receive(urlString: result.payload)
                case .creq:
                    do {
                        let req = try parsePaymentRequest(result.payload)
                        destination = .reqPay(req: req)
                    } catch {
                        onError(error)
                    }
                case .lightningAddress, .lnurlPay, .merchantCode:
                    // merchantCode payload is already converted to a lightning address
                    destination = .lnurl(userInput: result.payload)
                case .bitcoinAddress:
                    destination = .onchain(request: result.payload)
                default:
                    // TODO: ADD LOGGING
                    break
                }
            }

            // MARK: BUTTON "SEND" -
            Templates.Menu(
                configuration: {
                    $0.popoverAnchor = .bottom
                    $0.originAnchor = .top
                    $0.backgroundColor = Color.black.opacity(0.5)
                }
            ) {
                // iPads have no NFC reader
                if NFCNDEFReaderSession.readingAvailable {
                    Templates.MenuItem {
                        destination = .contactless
                    } label: { fade in
                        menuButtonLabel(title: String(localized: "Contactless"),
                                        subtitle: String(localized: "Pay a terminal using NFC"),
                                        imageSystemName: "wave.3.right",
                                        fade: fade)
                    }
                    .background(Color.black)
                }
                Templates.MenuItem {
                    destination = .send
                } label: { fade in
                    menuButtonLabel(title: String(localized: "Ecash"),
                                    subtitle: String(localized: "Create Token to Share"),
                                    imageSystemName: "banknote",
                                    fade: fade)
                }
                .background(Color.black)
                Templates.MenuItem {
                    destination = .payeeInput
                } label: { fade in
                    menuButtonLabel(title: String(localized: "Withdraw"),
                                    subtitle: String(localized: "Pay Out"),
                                    imageSystemName: "bolt.fill",
                                    fade: fade)
                }
                .background(Color.black)
            } label: { fade in
                menuLabel(imageName: "arrow.up", text: String(localized: "Send"), fade: fade)
            }
        }
    }

    private func menuLabel(imageName: String,
                           text: String,
                           fade: Bool) -> some View {
        Text("\(Image(systemName: imageName))  \(text)")
            .opacity(fade ? 0.5 : 1)
            .font(.title3)
            .fontWeight(.semibold)
            .padding(EdgeInsets(top: 20, leading: 0, bottom: 20, trailing: 0))
            .frame(maxWidth: .infinity)
            .background(Color.secondary.opacity(0.3))
            .cornerRadius(buttonCornerRadius)
            .lineLimit(1)
            .overlay(
                RoundedRectangle(cornerRadius: buttonCornerRadius)
                    .stroke(
                        LinearGradient(
                            colors: [Color.gray.opacity(0.6), Color.gray.opacity(0.2)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            )
    }
    
    private func menuButtonLabel(title: String,
                                 subtitle: String,
                                 imageSystemName: String,
                                 fade: Bool) -> some View {
        Color.clear.overlay(
            HStack {
                VStack(alignment: .leading) {
                    Text(title)
                        .foregroundStyle(.white)
                        .font(.title3)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.gray)
                }
                Spacer()
                Image(systemName: imageSystemName)
            }
        )
        .opacity(fade ? 0.5 : 1)
        .padding(EdgeInsets(top: 24, leading: 12, bottom: 24, trailing: 12))
    }
}
