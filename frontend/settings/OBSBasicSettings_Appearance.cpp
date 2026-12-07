#include "OBSBasicSettings.hpp"

#include <OBSApp.hpp>
#include <utility/platform.hpp>

#include <qt-wrappers.hpp>

#include <QColorDialog>
#include <QHBoxLayout>
#include <QLabel>

void OBSBasicSettings::InitAppearancePage()
{
	savedTheme = App()->GetTheme();
	const QString currentBaseTheme = savedTheme->isBaseTheme ? savedTheme->id : savedTheme->parent;

	for (const OBSTheme &theme : App()->GetThemes()) {
		if (theme.isBaseTheme && (HighContrastEnabled() || theme.isVisible || theme.id == currentBaseTheme)) {
			ui->theme->addItem(theme.name, theme.id);
		}
	}

	int idx = ui->theme->findData(currentBaseTheme);
	if (idx != -1) {
		ui->theme->setCurrentIndex(idx);
	}

	ui->themeVariant->setPlaceholderText(QTStr("Basic.Settings.Appearance.General.NoVariant"));

	/* Accent color row, below the style selector */
	auto *accentRow = new QWidget(ui->appearanceGeneral);
	auto *accentLayout = new QHBoxLayout(accentRow);
	accentLayout->setContentsMargins(0, 0, 0, 0);
	accentColorButton = new QPushButton(accentRow);
	accentColorButton->setObjectName("accentColorButton");
	accentColorButton->setToolTip(QTStr("Basic.Settings.Appearance.AccentColor.Choose"));
	accentColorButton->setMinimumWidth(140);
	accentColorReset = new QPushButton(QTStr("Basic.Settings.Appearance.AccentColor.Reset"), accentRow);
	accentLayout->addWidget(accentColorButton);
	accentLayout->addWidget(accentColorReset);
	accentLayout->addStretch();
	auto *accentLabel = new QLabel(QTStr("Basic.Settings.Appearance.AccentColor"), ui->appearanceGeneral);
	accentLabel->setBuddy(accentColorButton);
	ui->formLayout_37->insertRow(2, accentLabel, accentRow);

	connect(accentColorButton, &QPushButton::clicked, this, &OBSBasicSettings::chooseAccentColor);
	connect(accentColorReset, &QPushButton::clicked, this, [this]() { setAccentColor(QString()); });

	ui->appearanceFontScale->setDisplayTicks(true);

	connect(ui->appearanceFontScale, &QSlider::valueChanged, ui->appearanceFontScaleText,
		[this](int value) { ui->appearanceFontScaleText->setText(QString::number(value)); });
	ui->appearanceFontScaleText->setText(QString::number(ui->appearanceFontScale->value()));

	connect(App(), &OBSApp::StyleChanged, this, &OBSBasicSettings::updateAppearanceControls);
	updateAppearanceControls();
}

void OBSBasicSettings::LoadThemeList(bool reload)
{
	ProfileScope("OBSBasicSettings::LoadThemeList");

	const OBSTheme *currentTheme = App()->GetTheme();
	const QString currentBaseTheme = currentTheme->isBaseTheme ? currentTheme->id : currentTheme->parent;

	/* Nothing to do if current and last base theme were the same */
	const QString baseThemeId = ui->theme->currentData().toString();
	if (reload && baseThemeId == currentBaseTheme) {
		return;
	}

	ui->themeVariant->blockSignals(true);
	ui->themeVariant->clear();

	auto themes = App()->GetThemes();
	std::sort(themes.begin(), themes.end(), [](const OBSTheme &a, const OBSTheme &b) -> bool {
		return QString::compare(a.name, b.name, Qt::CaseInsensitive) < 0;
	});

	QString defaultVariant;
	const OBSTheme *baseTheme = App()->GetTheme(baseThemeId);

	for (const OBSTheme &theme : themes) {
		/* Skip non-visible themes */
		if (!theme.isVisible || theme.isHighContrast) {
			continue;
		}
		/* Skip non-child themes */
		if (theme.isBaseTheme || theme.parent != baseThemeId) {
			continue;
		}

		ui->themeVariant->addItem(theme.name, theme.id);
		if (baseTheme && theme.filename == baseTheme->filename) {
			defaultVariant = theme.id;
		}
	}

	int idx = ui->themeVariant->findData(currentTheme->id);
	if (idx != -1) {
		ui->themeVariant->setCurrentIndex(idx);
	}

	ui->themeVariant->setEnabled(ui->themeVariant->count() > 0);
	ui->themeVariant->blockSignals(false);
	/* If no variant is selected but variants are available set the first one. */
	if (idx == -1 && ui->themeVariant->count() > 0) {
		idx = ui->themeVariant->findData(defaultVariant);
		ui->themeVariant->setCurrentIndex(idx != -1 ? idx : 0);
	}
}

void OBSBasicSettings::LoadAppearanceSettings(bool reload)
{
	loading = true;

	LoadThemeList(reload);

	if (reload) {
		QString themeId = ui->theme->currentData().toString();
		if (ui->themeVariant->currentIndex() != -1) {
			themeId = ui->themeVariant->currentData().toString();
		}

		App()->SetTheme(themeId);
	}

	int fontScale = config_get_int(App()->GetUserConfig(), "Appearance", "FontScale");
	ui->appearanceFontScale->setValue(fontScale);

	int densityId = config_get_int(App()->GetUserConfig(), "Appearance", "Density");

	if (!reload) {
		const char *accent = config_get_string(App()->GetUserConfig(), "Appearance", "AccentColor");
		accentColor = accent && QColor(accent).isValid() ? QString::fromUtf8(accent) : QString();
	}

	QAbstractButton *densityButton = ui->appearanceDensityButtonGroup->button(densityId);
	if (densityButton) {
		densityButton->setChecked(true);
	}
	updateAppearanceControls();

	loading = false;
}

void OBSBasicSettings::SaveAppearanceSettings()
{
	config_t *config = App()->GetUserConfig();

	OBSTheme *currentTheme = App()->GetTheme();
	if (savedTheme != currentTheme) {
		config_set_string(config, "Appearance", "Theme", QT_TO_UTF8(currentTheme->id));
	}

	config_set_int(config, "Appearance", "FontScale", ui->appearanceFontScale->value());

	int densityId = ui->appearanceDensityButtonGroup->checkedId();
	config_set_int(config, "Appearance", "Density", densityId);

	config_set_string(config, "Appearance", "AccentColor", QT_TO_UTF8(accentColor));

	App()->SetTheme(currentTheme->id);
}

void OBSBasicSettings::on_theme_activated(int)
{
	LoadAppearanceSettings(true);
}

void OBSBasicSettings::on_themeVariant_activated(int)
{
	LoadAppearanceSettings(true);
}

void OBSBasicSettings::updateAppearanceControls()
{
	OBSTheme *theme = App()->GetTheme();
	enableAppearanceFontControls(theme->usesFontScale);
	enableAppearanceDensityControls(theme->usesDensity);
	if (!theme->usesFontScale || !theme->usesDensity) {
		ui->appearanceOptionsWarning->setVisible(true);
	} else {
		ui->appearanceOptionsWarning->setVisible(false);
	}
	style()->polish(ui->appearanceOptionsWarningLabel);
	updateAccentColorControls();
}

void OBSBasicSettings::chooseAccentColor()
{
	/* Start from the current accent, or the theme's own highlight color when the theme default is in use. */
	QColor initial(accentColor);
	if (!initial.isValid()) {
		initial = App()->palette().color(QPalette::Highlight);
	}

	QColor color = QColorDialog::getColor(initial, this, QTStr("Basic.Settings.Appearance.AccentColor.Choose"));
	if (color.isValid()) {
		setAccentColor(color.name(QColor::HexRgb));
	}
}

void OBSBasicSettings::setAccentColor(const QString &color)
{
	if (color == accentColor) {
		return;
	}

	accentColor = color;
	updateAccentColorControls();

	if (!loading) {
		appearanceChanged = true;
		EnableApplyButton(true);
	}
}

void OBSBasicSettings::updateAccentColorControls()
{
	if (!accentColorButton) {
		return;
	}

	const QColor color(accentColor);
	if (!color.isValid()) {
		accentColorButton->setText(QTStr("Basic.Settings.Appearance.AccentColor.Default"));
		accentColorButton->setStyleSheet(QString());
		accentColorReset->setEnabled(false);
		return;
	}

	/* Show the color itself, with readable text on top of it. */
	const QString text = color.lightnessF() > 0.6 ? "#000000" : "#ffffff";
	accentColorButton->setText(color.name(QColor::HexRgb).toUpper());
	accentColorButton->setStyleSheet(
		QString("QPushButton#accentColorButton { background-color: %1; color: %2; border: 1px solid %3; }")
			.arg(color.name(QColor::HexRgb), text, color.darker(130).name(QColor::HexRgb)));
	accentColorReset->setEnabled(true);
}

void OBSBasicSettings::enableAppearanceFontControls(bool enable)
{
	ui->appearanceFontScale->setEnabled(enable);
	ui->appearanceFontScaleText->setEnabled(enable);
}

void OBSBasicSettings::enableAppearanceDensityControls(bool enable)
{
	const QList<QAbstractButton *> buttons = ui->appearanceDensityButtonGroup->buttons();
	for (QAbstractButton *button : buttons) {
		button->setEnabled(enable);
	}
}
