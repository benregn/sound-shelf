import { logger } from "../lib/log";

export default defineBackground(() => {
  logger.debug("background started");
});
