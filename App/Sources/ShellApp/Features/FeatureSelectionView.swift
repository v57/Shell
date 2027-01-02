import ComponentKit
import SwiftUI

/// Every feature this device has, a row each with its switch, for the first launch (`FeatureWelcomeView`). The settings
/// have a page of their own for them (`SettingsView.featuresPane`), in the same words.
struct FeatureSelectionView: View {
  private let store: KitFeatures<FeatureID>

  /// The app's own store, or a seeded one (a preview, a test).
  init(store: KitFeatures<FeatureID>? = nil) {
    self.store = store ?? .shared
  }

  var body: some View {
    FormCard {
      ForEach(FeatureID.listed, id: \.self) { feature in
        // What another feature brings is off with it, and its own choice is kept.
        let needed = store.missing(for: feature).first
        FormRow(feature.title, help: needed.map { String(localized: "Needs \($0.title)") } ?? feature.help, systemImage: feature.systemImage, hue: feature.hue) {
          Toggle(feature.title, isOn: Binding(
            get: { store.isOn(feature) },
            set: { isOn in withKitAnimation { store.set(isOn, for: feature) } }
          ))
          .toggleStyle(.kitSwitch)
          .kitLabelsHidden()
          .disabled(needed != nil)
        }
      }
    }
  }
}
