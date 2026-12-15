-# Implement Qwen3.5 Vice Orchestrator Integration into the Existing Harness

> **FROZEN (owner directive 2026-12-14):** vice-orchestrator work deferred (board V001); record preserved. Not active scope.

> **STATUS: REJECTED 2026-12-14 — DO NOT PROCEED accepted by user (issue #1 closed; DECISIONS D-009).**
> Investigated, not implemented: hardware wall (12 GB VRAM, 10.9 GB resident Qwen4 pack; single residency)
> plus published evidence (arXiv 2611.33893, 2611.24324) and the lightweight-workers investigation (#8,
> findings accepted) show no measurable throughput path. Board task V001 remains Blocked. Reopen only on
> hardware change or explicit user reversal with a new authorised benchmark. This spec is retained as a
> historical design record.

## Objective

Extend the existing agent harness to support a two-tier orchestration architecture:

- **Oscar:** Swift-Qwen4 running through Basalt-Ada. Remains the primary orchestrator and architectural authority.
- **Vice:** Qwen3.5 running through llama.cpp. Becomes the secondary execution orchestrator.
- **Workers:** Qwen3.5 agents managed by Vice through the existing harness execution infrastructure.

The objective is to allow Oscar to delegate substantial implementation workloads to Vice, unload Swift-Qwen4 from Basalt-Ada, execute workloads using Qwen3.5, and subsequently restore Swift-Qwen4 once all Qwen3.5 activity has completely stopped.

This must integrate with the existing architecture rather than introducing an independent orchestration system.

## 1. Inspect the Existing Infrastructure First

Before implementation:

1. Inspect the entire existing harness architecture.
2. Identify how Oscar currently delegates tasks.
3. Identify how models are loaded, unloaded and switched through Basalt-Ada.
4. Identify how llama.cpp is currently installed, configured and served.
5. Detect the existing Qwen3.5 model installation, model path, quantisation, context configuration and server endpoint.
6. Identify existing agent execution, task queues, concurrency controls, process management and persistence mechanisms.
7. Identify any existing model lifecycle management functionality that can be reused.

Do not assume installation paths, ports, process names, model aliases or API endpoints.

Detect them from the actual environment and existing configuration.

Do not download another model if a usable Qwen3.5 installation already exists.

Do not modify the existing Swift-Qwen4 configuration unnecessarily.

## 2. Implement Vice as a Secondary Orchestrator

Create a dedicated Vice orchestration role using the existing Qwen3.5 installation through llama.cpp.

Vice's responsibilities:

- Receive delegated implementation workloads from Oscar.
- Interpret Oscar's implementation plans and acceptance criteria.
- Break workloads into executable subtasks when necessary.
- Assign tasks to Qwen3.5 workers.
- Manage dependencies between tasks.
- Coordinate concurrent execution.
- Monitor worker progress.
- Detect failures and initiate bounded retries.
- Run available tests and verification procedures.
- Maintain persistent execution state.
- Produce a consolidated execution report for Oscar.

Vice must not independently override Oscar's architectural decisions or redefine acceptance criteria.

Oscar retains final authority over architecture, integration and acceptance.

## 3. Implement Model Lifecycle Management

The harness must explicitly manage the transition between Basalt-Ada and llama.cpp.

### Phase A: Oscar preparation

While Swift-Qwen4 is active:

1. Oscar analyses the requested workload.
2. Oscar establishes the implementation plan.
3. Oscar identifies independent tasks and dependencies.
4. Oscar defines acceptance criteria.
5. Oscar creates a complete, persistent handoff for Vice.
6. Oscar explicitly authorises the transition to Vice.

Do not unload Swift-Qwen4 before the handoff is persisted successfully.

### Phase B: Transition to Vice

Once the handoff is complete:

1. Stop accepting new Swift-Qwen4 inference requests.
2. Wait for existing Basalt-Ada inference requests to finish.
3. Unload Swift-Qwen4 from Basalt-Ada using its supported lifecycle interface.
4. Confirm that the model has actually unloaded and released the resources required for the next model.
5. Verify that llama.cpp and the configured Qwen3.5 installation are available.
6. Start or activate Vice.
7. Verify successful inference before accepting delegated work.

Do not assume that sending an unload request means the model has unloaded.

Verify the actual model state.

### Phase C: Vice execution

Vice now manages the execution workload.

The harness must support:

- Multiple Qwen3.5 worker agents.
- Configurable concurrency.
- Independent task execution where dependencies permit.
- Persistent task state.
- Execution timeouts.
- Bounded retries.
- Worker cancellation.
- Failure recovery.
- Test execution.
- Result collection.
- Progress reporting.

Concurrency must be configurable rather than hardcoded.

Do not assume that increasing agent count increases GPU throughput. Allow the harness to schedule and benchmark concurrency.

### Phase D: Completion and shutdown

Vice must not declare the workload finished simply because its own orchestration task has ended.

Before restoring Swift-Qwen4:

1. Stop accepting new worker assignments.
2. Stop Vice from creating additional workers.
3. Wait for all active Qwen3.5 inference requests to finish.
4. Wait for all worker processes and subprocesses to terminate.
5. Confirm there are no outstanding queued tasks.
6. Confirm there are no active Qwen3.5 inference sessions.
7. Confirm all task results and execution state have been persisted.
8. Shut down Vice cleanly.
9. Stop or unload Qwen3.5 from llama.cpp if necessary.
10. Verify that the Qwen3.5 execution environment has released the resources needed by Basalt-Ada.

Only then may the harness proceed to restore Swift-Qwen4.

## 4. Critical Safety Requirement: Never Load Swift-Qwen4 While Qwen3.5 Is Active

This is a hard architectural invariant.

**Swift-Qwen4 must never be loaded into Basalt-Ada while any Qwen3.5 worker or Vice execution remains active.**

Implement a central model lifecycle state manager.

Suggested states:

- OSCAR_ACTIVE
- OSCAR_DRAINING
- OSCAR_UNLOADING
- MODEL_TRANSITION
- VICE_STARTING
- VICE_ACTIVE
- VICE_DRAINING
- VICE_STOPPING
- QWEN35_UNLOADING
- VERIFYING_RESOURCE_RELEASE
- OSCAR_RESTORING
- OSCAR_READY
- TRANSITION_FAILED

The state manager must enforce valid transitions.

Before restoring Oscar, require all of the following:

- No active Vice orchestration.
- No active Qwen3.5 workers.
- No outstanding Qwen3.5 inference requests.
- No queued Qwen3.5 work.
- No surviving worker subprocesses.
- Qwen3.5 has been unloaded or its server stopped as appropriate.
- Required GPU and system resources are available.
- Basalt-Ada is ready to load Swift-Qwen4.

Use process-level checks, server-level checks and model-state checks where available.

Do not rely exclusively on PID checks, API responses or in-memory counters.

Use a central lock or equivalent mutual-exclusion mechanism to prevent concurrent lifecycle transitions.

If any verification fails:

- Do not load Swift-Qwen4.
- Do not assume the environment is safe.
- Preserve execution state.
- Record the failure.
- Retry only when safe and within defined limits.
- Report the exact blocking condition.

A timeout must never be interpreted as successful shutdown.

## 5. Automatic Restoration of Oscar

Once Qwen3.5 has completely finished and all safety checks pass:

1. Restore the original Swift-Qwen4 configuration through Basalt-Ada.
2. Use the existing model configuration, quantisation and DFlash2 settings.
3. Verify that the expected model is loaded.
4. Verify that inference works.
5. Restore Oscar's orchestration session using the persisted handoff and execution report.
6. Present Vice's results, completed tasks, failed tasks, test results and outstanding issues to Oscar.
7. Allow Oscar to perform final review and integration.

Do not silently substitute another model or change model configurations.

If restoration fails, preserve the completed execution results and report the failure. Do not repeatedly unload and reload models without a bounded recovery policy.

## 6. Persistent Workload State

Vice must be recoverable independently of its model context.

Persist:

- Original Oscar request.
- Oscar's implementation plan.
- Acceptance criteria.
- Task identifiers.
- Task dependencies.
- Worker assignments.
- Task status.
- Execution attempts.
- Failure reports.
- Test results.
- Modified files.
- Completion reports.
- Model lifecycle state.
- Transition and recovery logs.

If Vice crashes, the harness must be able to reconstruct the workload and determine which tasks are safe to resume.

Never rely on model conversation history as the sole source of execution state.

## 7. Resource and Concurrency Management

The system must account for the actual hardware constraints.

Implement configurable:

- Maximum concurrent workers.
- Maximum active inference requests.
- Worker execution timeouts.
- Task retry limits.
- Queue scheduling.
- Resource availability checks.

Do not launch an unlimited number of Qwen3.5 agents.

Allow independent tasks to execute concurrently while respecting shared-file and dependency constraints.

Prevent multiple workers from unknowingly modifying the same files or conflicting resources.

## 8. Failure Handling

Explicitly handle:

- Qwen3.5 installation not detected.
- llama.cpp unavailable.
- Vice inference failure.
- Worker crash.
- Worker timeout.
- Basalt-Ada unload failure.
- Qwen3.5 shutdown failure.
- Model resource release failure.
- Swift-Qwen4 restoration failure.
- Harness restart during execution.
- Duplicate task execution.
- Interrupted task transitions.

The system must fail safely.

If Qwen3.5 is unavailable, Oscar must remain operational and receive a clear explanation. Do not unload Swift-Qwen4 unless the Vice execution environment is confirmed ready for handoff.

## 9. Testing Requirements

Create automated tests covering:

1. Successful detection of the existing Qwen3.5 installation.
2. Correct identification of the configured model and endpoint.
3. Successful Oscar-to-Vice handoff.
4. Successful Swift-Qwen4 unloading.
5. Successful Qwen3.5 activation.
6. Multiple concurrent workers.
7. Task dependency handling.
8. Worker failure and recovery.
9. Vice shutdown.
10. Detection of surviving Qwen3.5 processes.
11. Prevention of Swift-Qwen4 loading while workers remain active.
12. Successful restoration of Swift-Qwen4.
13. Harness restart and workload recovery.
14. Failed model transitions and safe recovery.

Include a specific negative test where a Qwen3.5 worker remains active during the restoration attempt. The harness MUST refuse to load Swift-Qwen4.

Also test a worker that has finished its task but still has an outstanding inference request.

## 10. Operational Reporting

Provide clear visibility into:

- Currently active orchestrator.
- Currently loaded model.
- Model serving backend.
- Number of active workers.
- Number of queued tasks.
- Number of completed tasks.
- Number of failed tasks.
- Current workload status.
- Model transition status.
- Reason Oscar restoration is blocked, if applicable.

Avoid unnecessary inference calls for status monitoring. Use the harness's own execution state and backend health checks.

## 11. Implementation Discipline

- Reuse existing harness components wherever possible.
- Do not create duplicate model managers.
- Do not introduce another model-serving backend.
- Do not download duplicate model files.
- Do not modify unrelated Oscar functionality.
- Do not remove existing capabilities.
- Keep the implementation modular.
- Document configuration and operational controls.
- Preserve backwards compatibility with existing single-orchestrator execution.

Do not stop after producing an architectural proposal. Implement the functionality, integrate it into the existing harness, run the tests and resolve implementation failures.

If an external dependency or missing capability prevents completion, document the exact blocker rather than silently implementing a workaround.

## Definition of Done

The implementation is complete when Oscar can:

1. Receive a substantial development request.
2. Create a structured implementation plan.
3. Hand the workload to Vice.
4. Unload Swift-Qwen4 from Basalt-Ada.
5. Activate Qwen3.5 through llama.cpp.
6. Have Vice coordinate multiple execution agents.
7. Complete and verify delegated tasks.
8. Shut down all Qwen3.5 activity.
9. Automatically restore Swift-Qwen4 through Basalt-Ada.
10. Review and integrate the completed work.

The most important requirement is absolute lifecycle safety: **Oscar must never be restored while any Qwen3.5 execution is still active.**

Begin by inspecting the existing implementation and configuration. Then implement incrementally, test each lifecycle transition, and continue until the definition of done is satisfied.
