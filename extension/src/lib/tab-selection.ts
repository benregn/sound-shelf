export interface SelectableTab {
  readonly id?: number;
  readonly url?: string;
}

export const parseTabIdParam = (tabIdParam: string | null): number | null => {
  if (tabIdParam === null || !/^\d+$/u.test(tabIdParam)) {
    return null;
  }
  const tabId = Number(tabIdParam);
  return Number.isSafeInteger(tabId) ? tabId : null;
};

export const selectTargetTab = <Tab extends SelectableTab>(
  tabs: readonly Tab[],
  tabIdParam: string | null,
  tabUrlParam: string | null
): Tab | undefined => {
  const tabId = parseTabIdParam(tabIdParam);
  if (tabId !== null) {
    return tabs.find((tab) => tab.id === tabId);
  }
  return tabUrlParam === null
    ? tabs[0]
    : tabs.find((tab) => tab.url?.startsWith(tabUrlParam) ?? false);
};
