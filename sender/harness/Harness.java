import ch.qos.logback.classic.Logger;
import ch.qos.logback.classic.spi.ILoggingEvent;
import ch.qos.logback.core.AppenderBase;
import org.slf4j.LoggerFactory;
import org.springframework.web.reactive.function.client.WebClient;
import uk.gov.hmcts.reform.pip.model.publication.Language;
import uk.gov.hmcts.reform.pip.model.publication.ListType;
import uk.gov.hmcts.reform.pip.model.publication.Sensitivity;
import uk.gov.hmcts.reform.pip.model.thirdparty.ThirdPartyOauthConfiguration;
import uk.gov.hmcts.reform.pip.publication.services.config.WebClientConfiguration;
import uk.gov.hmcts.reform.pip.publication.services.models.ThirdPartyPublicationMetadata;
import uk.gov.hmcts.reform.pip.publication.services.models.ThirdPartyTokenInfo;
import uk.gov.hmcts.reform.pip.publication.services.service.KeyVaultService;
import uk.gov.hmcts.reform.pip.publication.services.service.thirdparty.ThirdPartyApiService;
import uk.gov.hmcts.reform.pip.publication.services.service.thirdparty.ThirdPartyOauthService;
import uk.gov.hmcts.reform.pip.publication.services.service.thirdparty.ThirdPartyTokenCachingService;

import javax.cache.Cache;
import java.io.BufferedReader;
import java.io.PrintWriter;
import java.lang.reflect.Field;
import java.lang.reflect.Proxy;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Instant;
import java.time.LocalDateTime;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;

/**
 * Drives HMCTS's own third-party sender (ThirdPartyApiService, ThirdPartyOauthService and
 * ThirdPartyTokenCachingService from hmcts/pip-publication-services, unmodified) against a receiver.
 *
 * Only the edges are replaced: the Azure Key Vault lookup returns values from the environment, and the
 * Redis token cache is an in-memory map. The request building, OAuth call, token caching and the retry
 * policy are the real classes. Retry count and backoff are read from their application.yaml.
 *
 * Input: a schedule file, one event per line: "<offset_seconds> <NEW|UPDATE|DELETE> <uuid> <payload_bytes>".
 * Output: one line per event: "<seq> <action> <uuid> <start_iso> <end_iso> <SENT|GAVE_UP|NO_TOKEN|ERROR>".
 */
public class Harness {
    static final Map<String, String> OUTCOME = new ConcurrentHashMap<>();

    public static void main(String[] a) throws Exception {
        String destination = env("DESTINATION_URL");
        String tokenUrl = env("TOKEN_URL");
        Path schedule = Path.of(env("SCHEDULE"));
        Path out = Path.of(env("RESULTS"));
        int[] retry = readRetryConfig(Path.of(env("APPLICATION_YAML")));
        System.out.printf("sender config from application.yaml: num-of-retries=%d backoff=%ds%n", retry[0], retry[1]);

        Map<String, String> secrets = Map.of("id-key", env("CLIENT_ID"), "secret-key", env("CLIENT_SECRET"),
                                             "scope-key", env("SCOPE"));
        KeyVaultService keyVault = new KeyVaultService(null) {
            @Override
            public String getSecretValue(String name) {
                return secrets.get(name);
            }
        };
        Map<String, ThirdPartyTokenInfo> store = new ConcurrentHashMap<>();
        @SuppressWarnings("unchecked")
        Cache<String, ThirdPartyTokenInfo> cache = (Cache<String, ThirdPartyTokenInfo>) Proxy.newProxyInstance(
            Harness.class.getClassLoader(), new Class<?>[]{Cache.class}, (proxy, method, args) -> switch (method.getName()) {
                case "get" -> store.get((String) args[0]);
                case "put" -> { store.put((String) args[0], (ThirdPartyTokenInfo) args[1]); yield null; }
                default -> throw new UnsupportedOperationException(method.getName());
            });

        // Same construction as the webClientThirdParty bean in WebClientConfiguration.
        WebClient webClient = WebClient.builder().exchangeStrategies(WebClientConfiguration.STRATEGIES).build();
        ThirdPartyOauthService oauth = new ThirdPartyOauthService(webClient, keyVault, new ThirdPartyTokenCachingService(cache));
        ThirdPartyApiService api = new ThirdPartyApiService(webClient, oauth);
        set(api, "numOfRetries", retry[0]);
        set(api, "backoff", retry[1]);

        ThirdPartyOauthConfiguration cfg = new ThirdPartyOauthConfiguration();
        cfg.setUserId(UUID.fromString("11111111-1111-1111-1111-111111111111"));
        cfg.setDestinationUrl(destination);
        cfg.setTokenUrl(tokenUrl);
        cfg.setClientIdKey("id-key");
        cfg.setClientSecretKey("secret-key");
        cfg.setScopeKey("scope-key");

        Logger log = (Logger) LoggerFactory.getLogger(ThirdPartyApiService.class);
        AppenderBase<ILoggingEvent> tap = new AppenderBase<>() {
            @Override
            protected void append(ILoggingEvent e) {
                String m = e.getFormattedMessage();
                if (m.contains("successfully sent")) {
                    OUTCOME.put(e.getThreadName(), "SENT");
                } else if (m.contains("Failed to send")) {
                    OUTCOME.put(e.getThreadName(), "GAVE_UP");
                }
            }
        };
        tap.setContext(log.getLoggerContext());
        tap.start();
        log.addAppender(tap);

        ScheduledExecutorService pool = Executors.newScheduledThreadPool(Integer.parseInt(System.getenv().getOrDefault("THREADS", "16")));
        long t0 = System.nanoTime();
        int seq = 0;
        try (BufferedReader r = Files.newBufferedReader(schedule); PrintWriter w = new PrintWriter(Files.newBufferedWriter(out), true)) {
            String line;
            while ((line = r.readLine()) != null) {
                if (line.isBlank() || line.startsWith("#")) {
                    continue;
                }
                String[] f = line.trim().split("\\s+");
                double at = Double.parseDouble(f[0]);
                String action = f[1];
                UUID id = UUID.fromString(f[2]);
                int bytes = f.length > 3 ? Integer.parseInt(f[3]) : 2000;
                int n = seq++;
                long delay = (long) (at * 1e9) - (System.nanoTime() - t0);
                pool.schedule(() -> {
                    String name = "ev-" + n;
                    Thread.currentThread().setName(name);
                    Instant start = Instant.now();
                    String outcome;
                    try {
                        switch (action) {
                            case "NEW" -> api.sendNewPublicationToThirdParty(cfg, meta(id), payload(id, n, bytes), null, null);
                            case "UPDATE" -> api.sendUpdatedPublicationToThirdParty(cfg, meta(id), payload(id, n, bytes), null, null);
                            case "DELETE" -> api.notifyThirdPartyOfPublicationDeletion(cfg, id);
                            default -> throw new IllegalArgumentException(action);
                        }
                        outcome = OUTCOME.getOrDefault(name, "ERROR");
                    } catch (RuntimeException ex) {
                        // The sender has no token (token request failed and returned null) or threw.
                        outcome = ex.getMessage() != null && ex.getMessage().toLowerCase().contains("token") ? "NO_TOKEN" : "ERROR:" + ex.getClass().getSimpleName();
                    }
                    OUTCOME.remove(name);
                    synchronized (w) {
                        w.printf("%d %s %s %s %s %s%n", n, action, id, start, Instant.now(), outcome);
                    }
                }, Math.max(0, delay), TimeUnit.NANOSECONDS);
            }
            pool.shutdown();
            pool.awaitTermination(2, TimeUnit.HOURS);
        }
        System.out.println("events sent: " + seq);
        System.exit(0);
    }

    static ThirdPartyPublicationMetadata meta(UUID id) {
        LocalDateTime now = LocalDateTime.now();
        return ThirdPartyPublicationMetadata.builder().publicationId(id).listType(ListType.MAGISTRATES_PUBLIC_LIST)
            .locationName("Synthetic Magistrates' Court").contentDate(now).sensitivity(Sensitivity.PUBLIC)
            .language(Language.ENGLISH).displayFrom(now).displayTo(now.plusDays(2)).build();
    }

    /** Synthetic JSON only. "seq" lets the receiver side tell which version of a publication it holds. */
    static String payload(UUID id, int seq, int bytes) {
        String head = "{\"synthetic\":true,\"publicationId\":\"" + id + "\",\"seq\":" + seq + ",\"filler\":\"";
        return head + "x".repeat(Math.max(0, bytes - head.length() - 2)) + "\"}";
    }

    static int[] readRetryConfig(Path yaml) throws Exception {
        int retries = -1;
        int backoff = -1;
        for (String l : Files.readAllLines(yaml)) {
            String s = l.trim();
            if (s.startsWith("num-of-retries:")) {
                retries = Integer.parseInt(s.substring(s.indexOf(':') + 1).trim());
            } else if (s.startsWith("backoff:")) {
                backoff = Integer.parseInt(s.substring(s.indexOf(':') + 1).trim());
            }
        }
        if (retries < 0 || backoff < 0) {
            throw new IllegalStateException("retry config not found in " + yaml);
        }
        return new int[]{retries, backoff};
    }

    static void set(Object o, String field, int v) throws Exception {
        Field f = o.getClass().getDeclaredField(field);
        f.setAccessible(true);
        f.setInt(o, v);
    }

    static String env(String k) {
        String v = System.getenv(k);
        if (v == null) {
            throw new IllegalStateException("missing env " + k);
        }
        return v;
    }
}
