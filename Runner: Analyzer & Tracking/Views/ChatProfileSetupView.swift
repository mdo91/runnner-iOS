import RunCore
import SwiftUI

struct ChatProfileSetupView: View {
  let onSave: (RunnerChatProfile) -> Void
  let onCancel: () -> Void
  @Environment(\.dynamicTypeSize) private var typeSize
  @State private var draft: RunnerChatProfileDraft

  init(
    initialProfile: RunnerChatProfile?, onSave: @escaping (RunnerChatProfile) -> Void,
    onCancel: @escaping () -> Void
  ) {
    self.onSave = onSave
    self.onCancel = onCancel
    let imperial = AppRuntime.defaults.string(forKey: "units") == "imperial"
    let initial = initialProfile.flatMap { $0.isValid ? $0 : nil }
      ?? RunnerChatProfile(
        ageYears: 30, heightCm: 170, weightKg: 70,
        heightUnit: imperial ? "ft" : "cm", weightUnit: imperial ? "lb" : "kg")
    _draft = State(initialValue: RunnerChatProfileDraft(profile: initial))
  }

  private var wheelHeight: CGFloat { typeSize.isAccessibilitySize ? 190 : 150 }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          Text(profileCopy(
            "Tell Runner a little about you to personalize running guidance. Confirm your age, height and weight before continuing. Gender is optional. You can edit your profile later in Settings.",
            "Erzähle Runner etwas über dich, um Lauftipps anzupassen. Bestätige Alter, Körpergröße und Gewicht, bevor du fortfährst. Die Angabe zum Geschlecht ist freiwillig. Du kannst dein Profil später in den Einstellungen ändern."))
            .foregroundStyle(RunnerStyle.muted).fixedSize(horizontal: false, vertical: true)
          ageSection
          genderSection
          heightSection
          weightSection
          Text(profileCopy(
            "Converted wheel values are rounded for display. Switching units keeps your original measurement until you move a wheel.",
            "Umgerechnete Werte werden für die Anzeige gerundet. Beim Wechsel der Einheit bleibt dein ursprünglicher Messwert erhalten, bis du ein Auswahlrad bewegst."))
            .font(.footnote).foregroundStyle(RunnerStyle.muted)
            .fixedSize(horizontal: false, vertical: true)
        }.padding(20).frame(maxWidth: 700).frame(maxWidth: .infinity)
      }
      .background(RunnerStyle.background)
      .navigationTitle(profileCopy("Your runner profile", "Dein Laufprofil"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(profileCopy("Cancel", "Abbrechen"), action: onCancel)
            .accessibilityIdentifier("chat.profile.cancel")
        }
      }
      .safeAreaInset(edge: .bottom) {
        Button {
          guard draft.profile.isValid else { return }
          onSave(draft.profile)
        } label: {
          Text(profileCopy("Save profile", "Profil speichern"))
            .font(.headline).frame(maxWidth: .infinity).frame(minHeight: 44)
        }
        .buttonStyle(.borderedProminent).tint(RunnerStyle.accent).foregroundStyle(.black)
        .disabled(!draft.profile.isValid).accessibilityIdentifier("chat.profile.save")
        .padding(.horizontal, 20).padding(.vertical, 12).background(RunnerStyle.background)
      }
    }
  }

  private var ageSection: some View {
    Surface {
      VStack(alignment: .leading, spacing: 8) {
        heading(profileCopy("Age", "Alter"))
        Text(profileCopy("AI chat is for adults aged 18 or older.", "Der KI-Chat ist für Erwachsene ab 18 Jahren."))
          .font(.footnote).foregroundStyle(RunnerStyle.muted)
        Picker(profileCopy("Age in years", "Alter in Jahren"), selection: $draft.ageYears) {
          ForEach(RunnerChatProfile.ageBounds, id: \.self) { value in
            Text("\(value) " + profileCopy("years", "Jahre")).tag(value)
          }
        }.pickerStyle(.wheel).labelsHidden().frame(height: wheelHeight).clipped()
          .accessibilityLabel(profileCopy("Age in years", "Alter in Jahren"))
          .accessibilityIdentifier("chat.profile.age")
      }
    }
  }

  private var genderSection: some View {
    Surface {
      VStack(alignment: .leading, spacing: 8) {
        heading(profileCopy("Gender (optional)", "Geschlecht (optional)"))
        Text(profileCopy(
          "Share only what you choose. This is self-reported and is not read from Apple Health.",
          "Teile nur, was du möchtest. Diese Angabe stammt von dir und wird nicht aus Apple Health gelesen."))
          .font(.footnote).foregroundStyle(RunnerStyle.muted)
          .fixedSize(horizontal: false, vertical: true)
        Picker(profileCopy("Gender", "Geschlecht"), selection: $draft.gender) {
          Text(profileCopy("Not set", "Nicht festgelegt")).tag(nil as RunnerChatGender?)
          Text(profileCopy("Female", "Weiblich")).tag(RunnerChatGender.female as RunnerChatGender?)
          Text(profileCopy("Male", "Männlich")).tag(RunnerChatGender.male as RunnerChatGender?)
          Text(profileCopy("Non-binary", "Nichtbinär")).tag(RunnerChatGender.nonBinary as RunnerChatGender?)
          Text(profileCopy("Prefer not to say", "Keine Angabe")).tag(RunnerChatGender.preferNotToSay as RunnerChatGender?)
        }.pickerStyle(.wheel).labelsHidden().frame(height: wheelHeight).clipped()
          .accessibilityLabel(profileCopy("Gender (optional)", "Geschlecht (optional)"))
          .accessibilityIdentifier("chat.profile.gender")
      }
    }
  }

  private var heightSection: some View {
    Surface {
      VStack(alignment: .leading, spacing: 8) {
        heading(profileCopy("Height", "Körpergröße"))
        Picker(profileCopy("Height unit", "Einheit der Körpergröße"), selection: $draft.heightUnit) {
          Text("cm").tag("cm")
          Text(profileCopy("ft + in", "Fuß + Zoll")).tag("ft")
        }.pickerStyle(.segmented).accessibilityIdentifier("chat.profile.heightUnit")
        if draft.heightUnit == "cm" {
          Picker(profileCopy("Height in centimeters", "Körpergröße in Zentimetern"), selection: Binding(
            get: { draft.centimeterValue }, set: { draft.setCentimeters($0) }))
          {
            ForEach(RunnerChatProfileDraft.centimeterValues, id: \.self) { value in
              Text("\(value) cm").tag(value)
            }
          }.pickerStyle(.wheel).labelsHidden().frame(height: wheelHeight).clipped()
            .accessibilityLabel(profileCopy("Height in centimeters", "Körpergröße in Zentimetern"))
            .accessibilityIdentifier("chat.profile.heightCm")
        } else {
          HStack(spacing: 8) {
            Picker(profileCopy("Height feet", "Körpergröße in Fuß"), selection: Binding(
              get: { draft.feetValue }, set: { draft.setFeet($0) }))
            {
              ForEach(3...8, id: \.self) { value in
                Text("\(value) " + profileCopy("ft", "Fuß")).tag(value)
              }
            }.pickerStyle(.wheel).labelsHidden().frame(maxWidth: .infinity)
              .accessibilityLabel(profileCopy("Height feet", "Körpergröße in Fuß"))
              .accessibilityIdentifier("chat.profile.heightFeet")
            Picker(profileCopy("Height inches", "Körpergröße in Zoll"), selection: Binding(
              get: { draft.inchValue }, set: { draft.setInches($0) }))
            {
              ForEach(draft.inchValues, id: \.self) { value in
                Text("\(value) " + profileCopy("in", "Zoll")).tag(value)
              }
            }.pickerStyle(.wheel).labelsHidden().frame(maxWidth: .infinity)
              .accessibilityLabel(profileCopy("Height inches", "Körpergröße in Zoll"))
              .accessibilityIdentifier("chat.profile.heightInches")
          }.frame(height: wheelHeight).clipped()
        }
      }
    }
  }

  private var weightSection: some View {
    Surface {
      VStack(alignment: .leading, spacing: 8) {
        heading(profileCopy("Weight", "Gewicht"))
        Picker(profileCopy("Weight unit", "Gewichtseinheit"), selection: $draft.weightUnit) {
          Text("kg").tag("kg")
          Text("lb").tag("lb")
        }.pickerStyle(.segmented).accessibilityIdentifier("chat.profile.weightUnit")
        if draft.weightUnit == "kg" {
          HStack(spacing: 8) {
            Picker(profileCopy("Weight kilograms", "Gewicht in Kilogramm"), selection: Binding(
              get: { draft.kilogramValue }, set: { draft.setKilograms($0) }))
            {
              ForEach(RunnerChatProfileDraft.kilogramValues, id: \.self) { value in
                Text("\(value) kg").tag(value)
              }
            }.pickerStyle(.wheel).labelsHidden().frame(maxWidth: .infinity)
              .accessibilityLabel(profileCopy("Weight kilograms", "Gewicht in Kilogramm"))
              .accessibilityIdentifier("chat.profile.weightKg")
            Picker(profileCopy("Weight tenths of a kilogram", "Zehntelkilogramm"), selection: Binding(
              get: { draft.kilogramTenthsValue }, set: { draft.setKilogramTenths($0) }))
            {
              ForEach(draft.kilogramTenthsValues, id: \.self) { value in
                Text(profileCopy(".", ",") + "\(value)").tag(value)
              }
            }.pickerStyle(.wheel).labelsHidden().frame(maxWidth: .infinity)
              .accessibilityLabel(profileCopy("Weight tenths of a kilogram", "Zehntelkilogramm"))
              .accessibilityIdentifier("chat.profile.weightTenths")
          }.frame(height: wheelHeight).clipped()
        } else {
          Picker(profileCopy("Weight in pounds", "Gewicht in Pfund"), selection: Binding(
            get: { draft.poundValue }, set: { draft.setPounds($0) }))
          {
            ForEach(RunnerChatProfileDraft.poundValues, id: \.self) { value in
              Text("\(value) lb").tag(value)
            }
          }.pickerStyle(.wheel).labelsHidden().frame(height: wheelHeight).clipped()
            .accessibilityLabel(profileCopy("Weight in pounds", "Gewicht in Pfund"))
            .accessibilityIdentifier("chat.profile.weightLb")
        }
      }
    }
  }

  private func heading(_ title: String) -> some View {
    Text(title).font(.headline).accessibilityAddTraits(.isHeader)
  }
}

struct ChatConsentView: View {
  let onAccept: () -> Void
  let onCancel: () -> Void

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          Image(systemName: "figure.run.circle")
            .font(.system(size: 44)).foregroundStyle(RunnerStyle.accent).accessibilityHidden(true)
          Text(profileCopy("Choose AI running guidance", "KI-Lauftipps auswählen"))
            .font(.title2.bold()).accessibilityAddTraits(.isHeader)
          Text(profileCopy(
            "To answer your questions, Runner sends your messages, relevant conversation history, age, height, weight, optional self-reported gender, and an optional numerical workout summary through its backend to OpenAI. The summary may include available workout metrics, splits and simplified chart points.",
            "Um deine Fragen zu beantworten, sendet Runner deine Nachrichten, den relevanten Gesprächsverlauf, Alter, Körpergröße, Gewicht, die freiwillige Angabe zum Geschlecht und optional eine numerische Trainingszusammenfassung über seinen Server an OpenAI. Die Zusammenfassung kann verfügbare Trainingswerte, Zwischenzeiten und vereinfachte Diagrammpunkte enthalten."))
          Text(profileCopy(
            "Raw Health samples, GPS routes, and your account identifiers are not included in the workout summary. Avoid typing identifying or other sensitive information into chat.",
            "Die Trainingszusammenfassung enthält keine rohen Health-Daten, GPS-Strecken oder Kontokennungen. Gib im Chat keine identifizierenden oder anderen sensiblen Angaben ein."))
          Text(profileCopy(
            "OpenAI may retain this information for security and abuse prevention, as described in its API data policy.",
            "OpenAI kann diese Informationen gemäß seinen API-Datenrichtlinien zur Sicherheit und Missbrauchsprävention aufbewahren."))
          Text(profileCopy(
            "AI chat is for adults aged 18 or older. Chat supports running and training questions. Responses can be inaccurate and are fitness information, not medical diagnosis. You can withdraw OpenAI Chat consent in Settings. Local running statistics remain available without this permission.",
            "Der KI-Chat ist für Erwachsene ab 18 Jahren. Der Chat unterstützt Fragen zum Laufen und Training. Antworten können unzutreffend sein und dienen als Fitnessinformationen, nicht als medizinische Diagnose. Du kannst die Zustimmung zum OpenAI-Chat in den Einstellungen widerrufen. Lokale Laufstatistiken bleiben auch ohne diese Freigabe verfügbar."))
          Link(profileCopy("OpenAI API data policies", "OpenAI-API-Datenrichtlinien"),
            destination: URL(string: "https://developers.openai.com/api/docs/guides/your-data")!)
            .accessibilityIdentifier("chat.consent.policy")
        }.fixedSize(horizontal: false, vertical: true)
          .padding(24).frame(maxWidth: 700).frame(maxWidth: .infinity, alignment: .leading)
      }.background(RunnerStyle.background)
        .navigationTitle(profileCopy("OpenAI Chat", "OpenAI-Chat"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button(profileCopy("Not now", "Nicht jetzt"), action: onCancel)
              .accessibilityIdentifier("chat.consent.cancel")
          }
        }
        .safeAreaInset(edge: .bottom) {
          Button(action: onAccept) {
            Text(profileCopy("Agree and continue", "Zustimmen und fortfahren"))
              .font(.headline).frame(maxWidth: .infinity).frame(minHeight: 44)
          }.buttonStyle(.borderedProminent).tint(RunnerStyle.accent).foregroundStyle(.black)
            .accessibilityIdentifier("chat.consent.accept")
            .padding(.horizontal, 20).padding(.vertical, 12).background(RunnerStyle.background)
        }
    }
  }
}

private func profileCopy(_ english: String, _ german: String) -> String {
  AppLanguage.current == .german ? german : english
}
