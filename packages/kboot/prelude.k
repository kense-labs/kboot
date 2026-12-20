// KBoot Prelude — Opt-in unqualified decorator & core type aliases (`import kboot.prelude;`).
// Deliberately declares NO `namespace` so applications can write bare:
//   @Get("/v1/orders")  @Post("/v1/orders")  @RequireRole("admin")  @Throttle(60, 60000)
//   @OpenApi(...)  @CacheControl(...)  @Deprecated(...)  @Traced(...)  @TracedAsync(...)
//   @Table("orders")  @PrimaryKey  @Column(...)  @Indexed
//   @Aggregate(...)  @Entity(...)  @ValueObject(...)  @EventListener(...)
//   @Required  @MinLen(...)  @MaxLen(...)  @Range(...)  @Email  @Slug  @OneOf(...)  @PublicUrl
//   @Sensitive  @JsonName(...)  @JsonIgnore
//   @Job(...)  @Scheduled(...)  @WorkflowDef(...)
// Because K type aliases preserve nominal & decorator identity (§7.6.4 / §7.6.7),
// all compile-time `decorated<...>` discovery engines recognize them seamlessly.

import kboot_ddd;
import kboot_config;
import kboot_auth;
import kboot_validation;
import kboot_http;
import kboot_orm;
import kboot_realtime;
import kboot_queue;
import kboot_workflow;
import kboot_inertia;
import kboot_mesh;

// HTTP Route, Policy, Caching & OpenAPI Decorators
type Get = kboot_http::Get;
type Post = kboot_http::Post;
type Put = kboot_http::Put;
type Patch = kboot_http::Patch;
type Delete = kboot_http::Delete;
type Route = kboot_http::Route;
type AsyncGet = kboot_http::AsyncGet;
type AsyncPost = kboot_http::AsyncPost;
type AsyncPut = kboot_http::AsyncPut;
type AsyncPatch = kboot_http::AsyncPatch;
type AsyncDelete = kboot_http::AsyncDelete;
type AsyncRoute = kboot_http::AsyncRoute;
type Middleware = kboot_http::Middleware;
type UseMiddleware = kboot_http::UseMiddleware;
type RequireAuth = kboot_http::RequireAuth;
type RequireRole = kboot_http::RequireRole;
type Throttle = kboot_http::Throttle;
type CacheControl = kboot_http::CacheControl;
type Deprecated = kboot_http::Deprecated;
type OpenApi = kboot_http::OpenApi;

// AOP Tracing Wrapper Decorators
type Traced = kboot_config::Traced;
type TracedAsync = kboot_config::TracedAsync;

// ORM Model Decorators
type Table = kboot_orm::Table;
type Column = kboot_orm::Column;
type PrimaryKey = kboot_orm::PrimaryKey;
type Indexed = kboot_orm::Indexed;

// DDD Decorators
type BoundedContext = kboot_ddd::BoundedContext;
type Aggregate = kboot_ddd::Aggregate;
type Entity = kboot_ddd::Entity;
type ValueObject = kboot_ddd::ValueObject;
type DomainEventMeta = kboot_ddd::DomainEventMeta;
type EventListener = kboot_ddd::EventListener;
type CommandHandler = kboot_ddd::CommandHandler;
type QueryHandler = kboot_ddd::QueryHandler;
type Policy = kboot_ddd::Policy;
type Invariant = kboot_ddd::Invariant;

// Validation & JSON Codec Decorators
type Required = kboot_validation::Required;
type MinLen = kboot_validation::MinLen;
type MaxLen = kboot_validation::MaxLen;
type Range = kboot_validation::Range;
type Email = kboot_validation::Email;
type Slug = kboot_validation::Slug;
type Uuid = kboot_validation::Uuid;
type AlphaNum = kboot_validation::AlphaNum;
type OneOf = kboot_validation::OneOf;
type PublicUrl = kboot_validation::PublicUrl;
type Sensitive = kboot_validation::Sensitive;
type JsonName = kboot_validation::JsonName;
type JsonIgnore = kboot_validation::JsonIgnore;

// Queue, Scheduler, Workflow & Mesh Decorators
type Job = kboot_queue::Job;
type AsyncJob = kboot_queue::AsyncJob;
type Scheduled = kboot_queue::Scheduled;
type WorkflowDef = kboot_workflow::WorkflowDef;
type AsyncWorkflowDef = kboot_workflow::AsyncWorkflowDef;
type Service = kboot_mesh::Service;
type RpcEndpoint = kboot_mesh::RpcEndpoint;

// Core Framework Types
type Request = kboot_http::Request;
type Response = kboot_http::Response;
type RateLimiter = kboot_http::RateLimiter;
type Db = kboot_orm::Db;
type DistributedLock = kboot_orm::DistributedLock;
type WsHub = kboot_realtime::WsHub;
type CircuitBreaker = kboot_mesh::CircuitBreaker;
type ServiceInstance = kboot_mesh::ServiceInstance;
type DomainError = kboot_ddd::DomainError;
type UnitOfWork = kboot_ddd::UnitOfWork;
type EventCollector = kboot_ddd::EventCollector;
type ValidationBag = kboot_validation::ValidationBag;
type QueryBuilder = kboot_orm::QueryBuilder;
type ClaimedJob = kboot_queue::ClaimedJob;
type WorkflowHandle = kboot_workflow::WorkflowHandle;
type InertiaPage = kboot_inertia::InertiaPage;
type Config = kboot_config::Config;
type ConfigReport = kboot_config::ConfigReport;
type Metrics = kboot_config::Metrics;
type Logger = kboot_config::Logger;
type JwtKeyRing = kboot_auth::JwtKeyRing;
type Principal = kboot_auth::Principal;
type ResourceAcl = kboot_auth::ResourceAcl;
type GrantEntry = kboot_auth::GrantEntry;
type PresenceRegistry = kboot_realtime::PresenceRegistry;
type WakeHub = kboot_realtime::WakeHub;
type AggregateMeta = kboot_ddd::AggregateMeta;
type EntityId = kboot_ddd::EntityId;
type Money = kboot_ddd::Money;
type CorrelationContext = kboot_ddd::CorrelationContext;
type ProjectScope = kboot_ddd::ProjectScope;
type AuditEntry = kboot_ddd::AuditEntry;
type MeterReceipt = kboot_ddd::MeterReceipt;
type TraceContext = kboot_http::TraceContext;
type DbPool = kboot_orm::DbPool;
type DbPoolConfig = kboot_orm::DbPoolConfig;
type PooledConn = kboot_orm::PooledConn;
type DbPoolStats = kboot_orm::DbPoolStats;
type JwksKeyRing = kboot_auth::JwksKeyRing;
type ProjectPolicyGate = kboot_auth::ProjectPolicyGate;
type OtlpSpan = kboot_config::OtlpSpan;
type TlsCertStore = kboot_http::TlsCertStore;
type LayeredCache = kboot_realtime::LayeredCache;
type JwksRemoteCache = kboot_mesh::JwksRemoteCache;
type TxScope = kboot_orm::TxScope;
type MdcContext = kboot_config::MdcContext;
type OtlpBatcher = kboot_config::OtlpBatcher;
type LlmChatRequest = kboot_mesh::LlmChatRequest;
type LlmChatResponse = kboot_mesh::LlmChatResponse;
type ServiceCredentialRing = kboot_auth::ServiceCredentialRing;
type LatencyHist = kboot_config::LatencyHist;
type TcpSocket = kboot_http::TcpSocket;
type AsyncRequest = kboot_http::AsyncRequest;
type AsyncResponse = kboot_http::AsyncResponse;
type PoolLease = kboot_orm::PoolLease;
type TxGuard = kboot_orm::TxGuard;
type StmtGuard = kboot_orm::StmtGuard;
type MigrationLockGuard = kboot_orm::MigrationLockGuard;
type WsTunnelGuard = kboot_realtime::WsTunnelGuard;
type AsyncLayeredCache = kboot_realtime::AsyncLayeredCache;
type AsyncHttpCall = kboot_http::AsyncHttpCall;
type CircuitBreakerHandle = kboot_mesh::CircuitBreakerHandle;
type AsyncRedisClient = kboot_realtime::AsyncRedisClient;
type PgAsyncConn = kboot_orm::PgAsyncConn;
type JobLeaseGuard = kboot_queue::JobLeaseGuard;
type WorkflowRunGuard = kboot_workflow::WorkflowRunGuard;
type ReactorGuard = kboot_http::ReactorGuard;
type AsyncServerHandle = kboot_http::AsyncServerHandle;
type AsyncPeerLease = kboot_http::AsyncPeerLease;
