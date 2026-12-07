#include "MixerInsertSlots.hpp"

#include <widgets/OBSBasic.hpp>

#include <Idian/Utils.hpp>
#include <QApplication>
#include <algorithm>
#include <QMenu>
#include <QMouseEvent>
#include <QStyle>
#include <QStyleOptionButton>
#include <QStylePainter>
#include <QVBoxLayout>

#include "moc_MixerInsertSlots.cpp"

namespace {
/* Button properties that open a filter's own plug-in window: Audio Unit, VST3 and VST 2.x. */
constexpr const char *pluginInterfaceButtons[] = {"au_editor", "vst3_open_gui", "open_vst_settings"};

bool isAudioFilter(obs_source_t *filter)
{
	return (obs_source_get_output_flags(filter) & OBS_SOURCE_AUDIO) != 0;
}

QString filterTypeName(obs_source_t *filter)
{
	const char *name = obs_source_get_display_name(obs_source_get_id(filter));
	return QT_UTF8(name ? name : obs_source_get_id(filter));
}
} // namespace

MixerInsertButton::MixerInsertButton(const QString &text, QWidget *parent) : QAbstractButton(parent)
{
	setText(text);
	setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Fixed);
	setAttribute(Qt::WA_Hover);
	setFocusPolicy(Qt::TabFocus);
}

void MixerInsertButton::addClass(const char *name)
{
	idian::Utils::addClass(this, name);
}

QSize MixerInsertButton::sizeHint() const
{
	// Compact, DAW-like slots: one line of the (theme-scaled) slot font.
	return QSize(0, fontMetrics().height() + 6);
}

QSize MixerInsertButton::minimumSizeHint() const
{
	return sizeHint();
}

void MixerInsertButton::paintEvent(QPaintEvent *)
{
	QStylePainter painter(this);
	QStyleOptionButton option;
	option.initFrom(this);
	option.features = QStyleOptionButton::None;
	option.state |= isDown() ? QStyle::State_Sunken : QStyle::State_Raised;

	QRect contents = style()->subElementRect(QStyle::SE_PushButtonContents, &option, this);
	option.text = fontMetrics().elidedText(text(), Qt::ElideRight, std::max(contents.width(), 8));
	painter.drawControl(QStyle::CE_PushButton, option);
}

MixerInsertSlots::MixerInsertSlots(obs_source_t *source, QWidget *parent)
	: QWidget(parent),
	  weakSource(OBSGetWeakRef(source))
{
	setObjectName("mixerInsertSlots");
	setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Maximum);

	slotLayout = new QVBoxLayout(this);
	slotLayout->setContentsMargins(4, 4, 4, 0);
	slotLayout->setSpacing(2);
	slotLayout->setAlignment(Qt::AlignTop);

	instances().insert(this);

	signal_handler_t *handler = obs_source_get_signal_handler(source);
	sourceSignals.emplace_back(handler, "filter_add", obsFiltersChanged, this);
	sourceSignals.emplace_back(handler, "filter_remove", obsFiltersChanged, this);
	sourceSignals.emplace_back(handler, "reorder_filters", obsFiltersChanged, this);

	refresh();
}

MixerInsertSlots::~MixerInsertSlots()
{
	instances().erase(this);
	syncHeights();
	sourceSignals.clear();
	filterSignals.clear();
}

std::set<MixerInsertSlots *> &MixerInsertSlots::instances()
{
	static std::set<MixerInsertSlots *> all;
	return all;
}

void MixerInsertSlots::syncHeights()
{
	int rows = 0;
	for (MixerInsertSlots *strip : instances()) {
		rows = std::max(rows, strip->filterCount + 1);
	}
	for (MixerInsertSlots *strip : instances()) {
		strip->setPlaceholderCount(rows - strip->filterCount - 1);
	}
}

void MixerInsertSlots::setPlaceholderCount(int count)
{
	while ((int)placeholders.size() > count) {
		QWidget *placeholder = placeholders.back();
		placeholders.pop_back();
		slotLayout->removeWidget(placeholder);
		placeholder->deleteLater();
	}
	while ((int)placeholders.size() < count) {
		auto *placeholder = new MixerInsertButton(QString(), this);
		placeholder->addClass("mixer-insert");
		QSizePolicy policy = placeholder->sizePolicy();
		policy.setRetainSizeWhenHidden(true);
		placeholder->setSizePolicy(policy);
		placeholder->setFocusPolicy(Qt::NoFocus);
		placeholder->hide();
		slotLayout->addWidget(placeholder);
		placeholders.push_back(placeholder);
	}
}

void MixerInsertSlots::obsFiltersChanged(void *data, calldata_t *)
{
	QMetaObject::invokeMethod(static_cast<MixerInsertSlots *>(data), &MixerInsertSlots::scheduleRefresh,
				  Qt::QueuedConnection);
}

void MixerInsertSlots::scheduleRefresh()
{
	if (refreshPending) {
		return;
	}
	refreshPending = true;
	QMetaObject::invokeMethod(
		this,
		[this]() {
			refreshPending = false;
			refresh();
		},
		Qt::QueuedConnection);
}

void MixerInsertSlots::refresh()
{
	filterSignals.clear();
	placeholders.clear();
	filterCount = 0;

	while (QLayoutItem *item = slotLayout->takeAt(0)) {
		if (QWidget *widget = item->widget()) {
			widget->hide();
			widget->deleteLater();
		}
		delete item;
	}

	OBSSource source = OBSGetStrongRef(weakSource);
	if (!source) {
		return;
	}

	std::vector<OBSSource> filters;
	obs_source_enum_filters(
		source,
		[](obs_source_t *, obs_source_t *filter, void *param) {
			if (isAudioFilter(filter)) {
				static_cast<std::vector<OBSSource> *>(param)->emplace_back(filter);
			}
		},
		&filters);

#ifdef __APPLE__
	const QString bypassHint = QTStr("Basic.AudioMixer.Inserts.Tooltip.Mac");
#else
	const QString bypassHint = QTStr("Basic.AudioMixer.Inserts.Tooltip");
#endif

	for (const OBSSource &filter : filters) {
		signal_handler_t *handler = obs_source_get_signal_handler(filter);
		filterSignals.emplace_back(handler, "rename", obsFiltersChanged, this);
		filterSignals.emplace_back(handler, "enable", obsFiltersChanged, this);

		QString name = QT_UTF8(obs_source_get_name(filter));
		bool enabled = obs_source_enabled(filter);

		auto *button = new MixerInsertButton(name, this);
		button->addClass("mixer-insert");
		if (!enabled) {
			button->addClass("mixer-insert-bypassed");
		}
		button->setToolTip(
			QString("%1 (%2)%3\n%4")
				.arg(name, filterTypeName(filter),
				     enabled ? QString() : " - " + QTStr("Basic.AudioMixer.Inserts.Bypassed"),
				     bypassHint));
		button->setContextMenuPolicy(Qt::CustomContextMenu);

		OBSWeakSource weakFilter = OBSGetWeakRef(filter);
		connect(button, &QAbstractButton::clicked, this, [this, weakFilter]() { slotClicked(weakFilter); });
		connect(button, &QWidget::customContextMenuRequested, this,
			[this, button, weakFilter](const QPoint &pos) {
				showSlotMenu(weakFilter, button->mapToGlobal(pos));
			});

		slotLayout->addWidget(button);
	}

	auto *addButton = new MixerInsertButton(QStringLiteral("+"), this);
	addButton->addClass("mixer-insert");
	addButton->addClass("mixer-insert-empty");
	addButton->setToolTip(QTStr("Basic.AudioMixer.Inserts.Add"));
	addButton->setAccessibleName(QTStr("Basic.AudioMixer.Inserts.Add"));
	connect(addButton, &QAbstractButton::clicked, this, [this]() {
		if (OBSSource source = OBSGetStrongRef(weakSource)) {
			OBSBasic::Get()->OpenSourceFilter(source);
		}
	});
	slotLayout->addWidget(addButton);

	filterCount = (int)filters.size();
	syncHeights();
}

void MixerInsertSlots::slotClicked(OBSWeakSource weakFilter)
{
	OBSSource filter = OBSGetStrongRef(weakFilter);
	if (!filter) {
		return;
	}

	if (QApplication::keyboardModifiers() & Qt::AltModifier) {
		toggleBypass(filter);
		return;
	}

	if (!openPluginInterface(filter)) {
		showInFilters(filter);
	}
}

void MixerInsertSlots::showSlotMenu(OBSWeakSource weakFilter, const QPoint &globalPos)
{
	OBSSource filter = OBSGetStrongRef(weakFilter);
	if (!filter) {
		return;
	}

	QMenu menu(this);

	QAction *open = menu.addAction(QTStr("Basic.AudioMixer.Inserts.Open"));
	connect(open, &QAction::triggered, this, [this, weakFilter]() {
		if (OBSSource f = OBSGetStrongRef(weakFilter); f && !openPluginInterface(f)) {
			showInFilters(f);
		}
	});

	QAction *show = menu.addAction(QTStr("Basic.AudioMixer.Inserts.ShowInFilters"));
	connect(show, &QAction::triggered, this, [this, weakFilter]() {
		if (OBSSource f = OBSGetStrongRef(weakFilter)) {
			showInFilters(f);
		}
	});

	menu.addSeparator();

	QAction *bypass = menu.addAction(QTStr("Basic.AudioMixer.Inserts.Bypass"));
	bypass->setCheckable(true);
	bypass->setChecked(!obs_source_enabled(filter));
	connect(bypass, &QAction::triggered, this, [weakFilter]() {
		if (OBSSource f = OBSGetStrongRef(weakFilter)) {
			toggleBypass(f);
		}
	});

	menu.exec(globalPos);
}

bool MixerInsertSlots::openPluginInterface(obs_source_t *filter)
{
	OBSProperties props = obs_source_properties(filter);
	if (!props) {
		return false;
	}

	for (const char *name : pluginInterfaceButtons) {
		obs_property_t *button = obs_properties_get(props, name);
		if (button && obs_property_get_type(button) == OBS_PROPERTY_BUTTON && obs_property_visible(button) &&
		    obs_property_enabled(button)) {
			obs_property_button_clicked(button, filter);
			return true;
		}
	}
	return false;
}

void MixerInsertSlots::showInFilters(obs_source_t *filter)
{
	OBSSource source = OBSGetStrongRef(weakSource);
	if (source) {
		OBSBasic::Get()->OpenSourceFilter(source, filter);
	}
}

void MixerInsertSlots::toggleBypass(obs_source_t *filter)
{
	obs_source_set_enabled(filter, !obs_source_enabled(filter));
	OBSBasic::Get()->SaveProject();
}
