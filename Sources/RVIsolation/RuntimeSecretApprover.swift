import RVSecrets

extension RuntimeAdmissionSession {
    /// Nil when this runtime's admission has no approval service to ask.
    func secretRequestApprover() -> SecretRequestApprover? {
        guard let asker = askBackend else { return nil }
        return SecretRequestApprover(asker: asker) { [weak self] in self?.currentSubject() }
    }
}
