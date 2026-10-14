export interface SelectableTab {
  readonly id?: number;
  readonly url?: string;
}

export const selectTargetTab = <Tab extends SelectableTab>(
  tabs: readonly Tab[],
  tabUrlParam: string | null
): Tab | undefined =>
  tabUrlParam === null
    ? tabs[0]
    : tabs.find((tab) => tab.url?.startsWith(tabUrlParam) ?? false);
