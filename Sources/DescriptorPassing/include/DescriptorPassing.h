#ifndef DESCRIPTOR_PASSING_H
#define DESCRIPTOR_PASSING_H

/// Receive one file descriptor that a peer sent with SCM_RIGHTS.
/// Returns the descriptor, or -1 if the peer closed the socket or sent no descriptor.
int RufusReceiveDescriptor(int socket);

/// Send one file descriptor with SCM_RIGHTS. Returns 0 on success. Tests use this function.
int RufusSendDescriptor(int socket, int descriptor);

#endif
