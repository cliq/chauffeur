import Foundation
import ChauffeurCore

/// Antigravity CLI keeps its Google sign-in in the system keychain and has no
/// status command. `agy models` lists models only when signed in (or with a
/// configured Gemini API key or ADC), without running a model.
public struct AntigravityAuthentication: AgentAuthentication {
    private let runner: any SetupCommandRunning
    public init(runner: any SetupCommandRunning = ProcessSetupCommandRunner()) { self.runner = runner }

    /// Interactive `agy` shows the sign-in screen when no account is signed in.
    public func loginCommand(context: AuthenticationContext) async throws -> SetupCommand {
        guard context.kind == .antigravity else { throw ChauffeurError("wrong_agent", "This adapter only supports Antigravity") }
        return AuthenticationSupport.command(context, arguments: [])
    }

    public func status(context: AuthenticationContext) async -> SetupAuthStatus {
        guard context.kind == .antigravity else { return AuthenticationSupport.unavailable("This adapter only supports Antigravity.") }
        do {
            let result = try await runner.run(AuthenticationSupport.command(context, arguments: ["models"]), timeout: 20, outputLimit: AuthenticationSupport.outputLimit)
            return Self.status(output: result.output + "\n" + result.error, exitStatus: result.status)
        } catch { return AuthenticationSupport.unavailable("Could not run Antigravity to check its sign-in.") }
    }

    static func status(output: String, exitStatus: Int32) -> SetupAuthStatus {
        if output.localizedCaseInsensitiveContains("sign in") {
            return AuthenticationSupport.signInRequired("Open Antigravity and sign in with your Google account.")
        }
        guard exitStatus == 0, !AntigravityIntegration.parseModels(output).isEmpty else {
            return AuthenticationSupport.unavailable("Antigravity did not list its models. Open it in a terminal to check its sign-in.")
        }
        return SetupAuthStatus(phase: .connected, method: "Antigravity sign-in", checkedAt: Date(),
                               message: "Antigravity lists its models, so it is signed in. Account access and quota were not tested.")
    }
}
