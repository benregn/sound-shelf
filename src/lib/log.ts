export type LogContext = Readonly<
  Record<string, string | number | boolean | null>
>;

export interface Logger {
  debug: (message: string, context?: LogContext) => void;
  error: (message: string, context?: LogContext) => void;
  info: (message: string, context?: LogContext) => void;
  warn: (message: string, context?: LogContext) => void;
}

type ConsoleSink = Logger;

const PREFIX = "[bib-grabber]";

export const createLogger = (sink: ConsoleSink = console): Logger => {
  const write = (
    level: keyof ConsoleSink,
    message: string,
    context?: LogContext
  ) => {
    if (context === undefined) {
      sink[level](`${PREFIX} ${message}`);
    } else {
      sink[level](`${PREFIX} ${message}`, context);
    }
  };

  return {
    debug: (message, context) => {
      write("debug", message, context);
    },
    error: (message, context) => {
      write("error", message, context);
    },
    info: (message, context) => {
      write("info", message, context);
    },
    warn: (message, context) => {
      write("warn", message, context);
    },
  };
};

export const logger = createLogger();
