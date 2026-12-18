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
type OneOf = kboot_validation::OneOf;
type PublicUrl = kboot_validation::PublicUrl;
type Sensitive = kboot_validation::Sensitive;
type JsonName = kboot_validation::JsonName;
type JsonIgnore = kboot_validation::JsonIgnore;

// Queue, Scheduler, Workflow & Mesh Decorators
type Job = kboot_queue::Job;
type Scheduled = kboot_queue::Scheduled;
type WorkflowDef = kboot_workflow::WorkflowDef;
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
