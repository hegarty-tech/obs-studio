#pragma once

#include <obs.hpp>

#include <QPushButton>
#include <QWidget>

#include <set>
#include <vector>

class QVBoxLayout;

/* One insert slot in a mixer channel strip: shows a filter's name, elided to the strip width. */
class MixerInsertButton : public QPushButton {
	Q_OBJECT

	QString fullText;

public:
	explicit MixerInsertButton(const QString &text, QWidget *parent = nullptr);

	void setFullText(const QString &text);
	QSize sizeHint() const override;
	QSize minimumSizeHint() const override;

protected:
	void resizeEvent(QResizeEvent *event) override;

private:
	void updateElidedText();
};

/* DAW-style insert slots for a mixer channel strip: one button per audio filter, in Filters dialog order.
 * Clicking a slot opens the filter's plug-in interface (Audio Unit, VST) or, for other filters, its page in
 * the Filters dialog. Alt/Option-click toggles bypass. The empty slot at the end opens the Filters dialog. */
class MixerInsertSlots : public QWidget {
	Q_OBJECT

	OBSWeakSource weakSource;
	QVBoxLayout *slotLayout;
	std::vector<OBSSignal> sourceSignals;
	std::vector<OBSSignal> filterSignals;
	bool refreshPending = false;

	static void obsFiltersChanged(void *data, calldata_t *params);

	/* Every channel strip gets the same number of slot rows (padding with invisible placeholders) so the
	 * faders and meters line up across strips. */
	static std::set<MixerInsertSlots *> &instances();
	static void syncHeights();
	void setPlaceholderCount(int count);
	int filterCount = 0;
	std::vector<QWidget *> placeholders;

	void scheduleRefresh();
	void refresh();
	void slotClicked(OBSWeakSource weakFilter);
	void showSlotMenu(OBSWeakSource weakFilter, const QPoint &globalPos);

	static bool openPluginInterface(obs_source_t *filter);
	void showInFilters(obs_source_t *filter);
	static void toggleBypass(obs_source_t *filter);

public:
	explicit MixerInsertSlots(obs_source_t *source, QWidget *parent = nullptr);
	~MixerInsertSlots();
};
